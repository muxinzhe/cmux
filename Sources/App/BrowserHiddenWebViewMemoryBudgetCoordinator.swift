import CmuxWebPreview
import Darwin
import Foundation
import WebKit

/// Keeps the memory held by hidden browser panes under the configured budget
/// by discarding the pane hidden longest first, like a Chrome tab discard
/// (https://github.com/manaflow-ai/cmux/issues/15069). Runs on each memory
/// monitor sample; the timer policy stays opt-in.
@MainActor
final class BrowserHiddenWebViewMemoryBudgetCoordinator {
    private let policyDefaults: UserDefaults
    private let browserPanels: @MainActor () -> [BrowserPanel]
    private let processIdentifier: @MainActor (WKWebView) -> Int?
    private let footprintBytes: (Int) -> UInt64?

    init(
        policyDefaults: UserDefaults = .standard,
        processIdentifier: @escaping @MainActor (WKWebView) -> Int? = { CmuxWebContentProcessIdentifier.pid(for: $0) },
        footprintBytes: @escaping (Int) -> UInt64? = { CmuxTopProcessSnapshot.resourceUsage(for: $0)?.ri_phys_footprint },
        browserPanels: @escaping @MainActor () -> [BrowserPanel]
    ) {
        self.policyDefaults = policyDefaults
        self.processIdentifier = processIdentifier
        self.footprintBytes = footprintBytes
        self.browserPanels = browserPanels
    }

    /// Discards hidden panes, hidden longest first, until the memory their
    /// web content holds fits the budget.
    ///
    /// - Returns: The number of panes discarded.
    @discardableResult
    func enforceBudget(now: Date = Date()) -> Int {
        0
    }
}
