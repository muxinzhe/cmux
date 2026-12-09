import Foundation

extension TerminalController {
    nonisolated func v2BrowserDesignMode(
        params: [String: Any],
        statusOnly: Bool
    ) -> V2CallResult {
        .err(
            code: "unsupported",
            message: "Browser Design Mode is not available in cmuxlite.",
            data: nil
        )
    }
}
