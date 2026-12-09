import Foundation

/// Mobile browser streaming is stripped in cmuxlite.
extension TerminalController {
    func v2MobileBrowserDispatch(
        method: String,
        params: [String: Any],
        connectionID: UUID?
    ) async -> V2CallResult {
        .err(code: "unsupported", message: "Mobile browser streaming is disabled in cmuxlite", data: nil)
    }
}
