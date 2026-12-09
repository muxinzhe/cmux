import CmuxControlSocket
import Foundation

/// Browser REPL is stripped in cmuxlite.
extension TerminalController {
    nonisolated static func isBrowserReplMethod(_ method: String) -> Bool {
        method == "browser.repl.eval" || method == "browser.repl.reset" || method == "browser.repl.list"
    }

    nonisolated func v2BrowserReplResponse(request: ControlRequest) async -> String {
        v2Result(
            id: request.id?.foundationObject,
            .err(code: "unsupported", message: "Browser REPL is disabled in cmuxlite", data: nil)
        )
    }

    nonisolated static var browserReplOtherUserMessage: String {
        "The browser REPL is disabled in cmuxlite"
    }
}
