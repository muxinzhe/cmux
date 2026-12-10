import CmuxMobileHost
import Foundation

extension TerminalController {
    func v2MobileDirectorySearch(
        params: [String: Any],
        filesystemJobQuota: MobileTaskFilesystemJobQuota
    ) async -> V2CallResult {
        _ = (params, filesystemJobQuota)
        return .err(code: "unsupported", message: "Mobile host is disabled in cmuxlite", data: nil)
    }
}
