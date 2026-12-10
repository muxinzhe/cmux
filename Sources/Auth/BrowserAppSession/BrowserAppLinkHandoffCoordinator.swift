import Foundation

/// Disabled browser app-session handoff stub in cmuxlite.
@MainActor
final class BrowserAppLinkHandoffCoordinator {
    init() {}

    @discardableResult
    func start(
        sourcePanelID: UUID,
        destinationURL: URL,
        isCurrent: @escaping @MainActor () -> Bool,
        openNavigation: @escaping @MainActor (BrowserAppSessionNavigation) -> Bool,
        openRecovery: @escaping @MainActor () -> Bool
    ) -> Bool {
        _ = (sourcePanelID, destinationURL, isCurrent, openNavigation, openRecovery)
        return false
    }

    func cancel(sourcePanelID: UUID) {
        _ = sourcePanelID
    }

    func cancelAll() {}
}
