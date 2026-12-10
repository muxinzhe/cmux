import AppKit

extension AppDelegate {
    @discardableResult
    func performAccountSignInWorkspaceAction(
        tabManager preferredTabManager: TabManager? = nil,
        preferredWindow: NSWindow? = nil,
        debugSource: String = "accountSignIn"
    ) -> Bool {
        _ = (preferredTabManager, preferredWindow, debugSource)
        return false
    }
}
