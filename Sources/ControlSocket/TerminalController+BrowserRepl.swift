import CmuxWebPreview
import CmuxControlSocket
import Foundation

/// Built-in browser RPC stubs in cmuxlite.
extension TerminalController {
    nonisolated static func isBrowserReplMethod(_ method: String) -> Bool {
        method == "browser.repl.eval" || method == "browser.repl.reset" || method == "browser.repl.list"
    }

    nonisolated func v2BrowserReplResponse(request: ControlRequest) async -> String {
        v2Result(
            id: request.id?.foundationObject,
            .err(code: "unsupported", message: "Built-in browser is disabled in cmuxlite", data: nil)
        )
    }

    nonisolated static var browserReplOtherUserMessage: String {
        "Built-in browser is disabled in cmuxlite"
    }

    nonisolated func browserReplTabRefusalMessage(_ surfaceID: UUID) -> String? {
        nil
    }

    nonisolated func v2BrowserKeyboardNativeResponse(
        request: ControlRequest,
        event: BrowserKeyboardEvent,
        action: BrowserKeyboardAction
    ) async -> String {
        v2Result(
            id: request.id?.foundationObject,
            .err(code: "unsupported", message: "Built-in browser is disabled in cmuxlite", data: nil)
        )
    }

    nonisolated func v2BrowserKeyboardNativeResponseSync(
        request: ControlRequest,
        event: BrowserKeyboardEvent,
        action: BrowserKeyboardAction
    ) -> String {
        v2Result(
            id: request.id?.foundationObject,
            .err(code: "unsupported", message: "Built-in browser is disabled in cmuxlite", data: nil)
        )
    }
}
