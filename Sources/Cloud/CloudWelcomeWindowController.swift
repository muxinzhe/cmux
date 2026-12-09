import AppKit
import CmuxProductAnalytics
import Foundation

/// Disabled Cloud Welcome stubs in cmuxlite.
enum CloudCreationGate: Equatable {
    case proceed
    case introduceCloud

    static func resolve(
        isAvailable: Bool,
        isEnabled: Bool,
        canRunCloudOperations: Bool?,
        isAuthInProgress: Bool
    ) -> CloudCreationGate {
        .proceed
    }
}

enum CloudWelcomeNextStep {
    static func hasSharedTeamAccess(availableTeamCount: Int) -> Bool {
        availableTeamCount > 1
    }
}

@MainActor
final class CloudWelcomeWindowController: NSObject {
    nonisolated static let campaignVersion = "0.65.1"
    nonisolated static let seenVersionDefaultsKey = "cmux.cloud.welcome.seenVersion"

    func presentIfNeeded(over window: NSWindow?) {}
    func presentIntroduction(over window: NSWindow?) {}
    func present(
        over window: NSWindow?,
        trigger: CloudWelcomeTrigger,
        onEnabled: (@MainActor () -> Void)? = nil
    ) {}
}
