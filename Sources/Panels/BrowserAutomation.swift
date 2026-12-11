import CmuxWebPreview
import Foundation

enum BrowserProfileAutomationError: LocalizedError, CustomStringConvertible {
    case missingName
    case missingProfile
    case browserDisabled
    case invalidProfileSelector
    case multipleProfileSelectors
    case profileRequiresBrowserPane
    case profileUnavailableInRemoteWorkspace
    case profileNotFound(String)
    case ambiguousProfile(String, [BrowserProfileDefinition])
    case profileCreationFailed(String)
    case profileRenameFailed(String)
    case cannotDeleteDefaultProfile
    case profileInUse(String, Int)
    case profileDeleteFailed(String)
    case profileClearFailed(String)

    var errorDescription: String? { "Built-in browser is disabled in cmuxlite" }
    var description: String { errorDescription ?? "Built-in browser is disabled in cmuxlite" }
}
