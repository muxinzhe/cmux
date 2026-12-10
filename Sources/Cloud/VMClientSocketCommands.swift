import CmuxControlSocket
import Foundation

extension TerminalController {
    nonisolated func socketWorkerCloudVMResponse(
        method: String,
        id: Any?,
        params: [String: Any]
    ) -> String {
        _ = (method, params)
        return v2Error(id: id, code: "unsupported", message: "Cloud VMs are disabled in cmuxlite")
    }

    nonisolated func socketWorkerRemotesResponse(
        method: String,
        id: Any?,
        params: [String: Any]
    ) -> String {
        _ = (method, params)
        return v2Error(id: id, code: "unsupported", message: "Cloud remotes are disabled in cmuxlite")
    }

    nonisolated func socketWorkerAIAccountsResponse(
        method: String,
        id: Any?,
        params: [String: Any]
    ) -> String {
        _ = (method, params)
        return v2Error(id: id, code: "unsupported", message: "Cloud AI accounts are disabled in cmuxlite")
    }
}
