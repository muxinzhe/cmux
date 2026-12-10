import CMUXAuthCore
import CmuxAuthRuntime
import Foundation

/// Disabled no-op auth client in cmuxlite (always signed out, zero network/StackAuth calls).
private struct DisabledAuthClient: AuthClient {
    func accessToken() async -> String? { nil }
    func resolvedAccessToken(forceRefresh: Bool) async throws -> String? { nil }
    func refreshToken() async -> String? { nil }
    func forceRefreshAccessToken() async -> String? { nil }
    func currentUser(throwOnMissing: Bool) async throws -> CMUXAuthUser? { nil }
    func listTeams() async throws -> [CMUXAuthTeam] { [] }
    func sendMagicLinkEmail(email: String, callbackURL: String) async throws -> String { throw AuthClientError.unsupported }
    func signInWithMagicLink(code: String) async throws { throw AuthClientError.unsupported }
    func signInWithCredential(email: String, password: String) async throws { throw AuthClientError.unsupported }
    func signInWithOAuth(provider: String, anchor: any AuthPresentationAnchoring) async throws { throw AuthClientError.unsupported }
    func storedAccessToken() async -> String? { nil }
    func clearLocalSession() async {}
    func clearLocalSession(ifRefreshTokenMatches refreshToken: String) async {}
    func revokeSession(accessToken: String?, refreshToken: String?) async throws {}
    func freshAccessToken(accessToken: String?, refreshToken: String) async -> String? { nil }
}

/// Signed-out macOS auth composition stub in cmuxlite.
@MainActor
struct MacAuthComposition {
    let coordinator: AuthCoordinator
    let callbackRouter: AuthCallbackRouter
    let browserAppSession: BrowserAppSessionController
    let accountFlow: HostAccountFlow

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) {
        _ = environment
        let userCache = CMUXAuthIdentityStore(keyValueStore: defaults, key: "cmux.auth.cachedUser")
        let sessionCache = CMUXAuthSessionCache(keyValueStore: defaults, key: "cmux.auth.hasTokens")
        let teamSelection = CMUXAuthTeamSelectionStore(keyValueStore: defaults, key: "cmux.auth.selectedTeamID")
        let config = AuthConfig(
            stack: CMUXAuthConfig(projectId: "", publishableClientKey: ""),
            magicLinkCallbackURL: "",
            apiBaseURL: ""
        )
        let coordinator = AuthCoordinator(
            client: DisabledAuthClient(),
            sessionCache: sessionCache,
            userCache: userCache,
            teamSelection: teamSelection,
            anchor: AuthPresentationContextProvider(),
            config: config,
            launch: AuthLaunchOptions(
                clearAuthRequested: false,
                mockDataEnabled: false,
                environment: [:],
                includesDevAuth: false
            )
        )
        self.coordinator = coordinator
        self.callbackRouter = AuthCallbackRouter(extraAllowedScheme: nil)
        self.browserAppSession = BrowserAppSessionController(
            coordinator: coordinator,
            webOrigin: nil,
            projectID: nil,
            defaults: defaults
        )
        self.accountFlow = HostAccountFlow(coordinator: coordinator)
    }

    func start() {}
}
