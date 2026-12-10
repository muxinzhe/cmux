import CmuxControlSocket
import Foundation

extension TerminalController {
    nonisolated static let authTeamSocketMethods: Set<String> = [
        "auth.team.list", "auth.team.use", "auth.team.create",
        "auth.team.members", "auth.team.invite", "auth.team.invite_link",
        "auth.team.revoke_invite", "auth.team.remove_member", "auth.team.open_members",
        "auth.team.invitations", "auth.team.accept_invite", "auth.team.decline_invite",
    ]

    nonisolated func v2AuthTeamResponse(_ request: V2SocketRequest) -> String {
        v2Error(id: request.id, code: "unsupported", message: "Cloud auth is disabled in cmuxlite")
    }

    nonisolated func v2AuthTeamResponseAsync(_ request: ControlRequest) async throws -> String {
        v2Error(id: request.id?.foundationObject, code: "unsupported", message: "Cloud auth is disabled in cmuxlite")
    }
}
