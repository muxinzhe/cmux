import Foundation

/// Browser data import is stripped in cmuxlite.
extension TerminalController {
    func v2BrowserImportDialog(params: [String: Any]) -> V2CallResult {
        .err(code: "unsupported", message: "Browser import is disabled in cmuxlite", data: nil)
    }
}
