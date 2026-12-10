import CmuxAuthRuntime
import CmuxCloud
import CMUXMobileCore
import CmuxSettingsUI
import Foundation
import Observation

/// Signed-out account flow stub in cmuxlite (Cloud/Auth disabled).
@MainActor
@Observable
final class HostAccountFlow: AccountFlow {
    let coordinator: AuthCoordinator

    var currentIdentity: AccountIdentity? { nil }
    var availableTeams: [AccountTeamSummary] { [] }
    var selectedTeamID: String? { nil }
    var confirmedTeamID: String? { nil }
    var isAuthenticated: Bool { false }
    var isWorkingOnAuth: Bool { false }
    var isPresentingSignIn: Bool { false }
    var signInIsSlow: Bool { false }
    var isSelectingTeam: Bool { false }
    var isCreatingTeam: Bool { false }
    var isSwitchingAccount: Bool { false }
    var isCompletingSignIn: Bool { false }
    var isProActive: Bool { false }
    var planTier: CmuxPlanTier? { nil }
    var upgradeOffer: CmuxPlanTier? { nil }
    var isProUpgradeAvailable: Bool { false }
    var canManageBilling: Bool { false }
    var planBillingSource: AccountPlanBillingSource? { nil }
    var billingPlanIdentityID: String? { nil }
    var hasLoadedBillingPlan: Bool { false }
    var manualSignInURL: URL? { nil }

    init(coordinator: AuthCoordinator) {
        self.coordinator = coordinator
    }

    func selectTeam(id: String?) async throws { _ = id; throw AuthClientError.unsupported }
    func createTeam(displayName: String) async throws -> AccountTeamSummary { _ = displayName; throw AuthClientError.unsupported }
    func startSignIn() {}
    func signIn() async -> Bool { false }
    func openSignInInDefaultBrowser() {}
    func handleCallbackURL(_ url: URL, delivery: AuthCallbackDelivery) async -> Bool { _ = (url, delivery); return false }
    func signOut() async {}
    func signOut(timeout: TimeInterval) async { _ = timeout }
    func switchAccount() async {}
    func refreshCurrentUser() async {}
    func openProUpgrade() {}
    func openProUpgrade(source: ProUpgradeSource) { _ = source }
    func prefetchProUpgrade() {}
    func refreshBillingPlan() async {}
    @discardableResult func refreshBillingPlanAndReportSuccess() async -> Bool { false }
    func openBillingPortal() {}
}
