import CmuxAuthRuntime
import Foundation

/// Disabled browser app-session stub in cmuxlite.
@MainActor
final class BrowserAppSessionController {
    init(
        coordinator: AuthCoordinator,
        webOrigin: URL?,
        projectID: String?,
        defaults: UserDefaults = .standard
    ) {
        _ = (coordinator, webOrigin, projectID, defaults)
    }

    func register(_ panel: BrowserPanel) { _ = panel }
    func beginAuthTransition() {}
    func resumeAfterSignIn() async {}
    func clearCmuxWebSession() async {}
}
