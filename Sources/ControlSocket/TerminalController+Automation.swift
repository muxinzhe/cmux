import Foundation

struct CmuxAutomationEventOrigin: Codable, Equatable, Sendable {
    let ruleID: String
    let chain: [String]

    init(ruleID: String, chain: [String]) {
        self.ruleID = ruleID
        self.chain = chain
    }

    var foundationObject: [String: Any] {
        [
            "rule_id": ruleID,
            "chain": chain,
            "depth": chain.count
        ]
    }
}

struct CmuxAutomationInvocationContext {
    @TaskLocal static var focusAllowed: Bool?
    @TaskLocal static var eventOrigin: CmuxAutomationEventOrigin?
}

extension TerminalController {
    nonisolated static func automationCommandEnvelope(
        from rawCommand: String
    ) -> (command: String, origin: CmuxAutomationEventOrigin?)? {
        nil
    }

    nonisolated static func automationFocusSuppressedMessage() -> String {
        "Focus is suppressed during automation"
    }

    @MainActor
    func stopAutomationEngine() {}

    nonisolated func v2AutomationList() -> V2CallResult {
        .err(code: "unsupported", message: "Automation is disabled in cmuxlite", data: nil)
    }

    nonisolated func v2AutomationShow(params: [String: Any]) -> V2CallResult {
        _ = params
        return .err(code: "unsupported", message: "Automation is disabled in cmuxlite", data: nil)
    }

    nonisolated func v2AutomationTest(params: [String: Any]) -> V2CallResult {
        _ = params
        return .err(code: "unsupported", message: "Automation is disabled in cmuxlite", data: nil)
    }

    nonisolated func v2AutomationSetEnabled(params: [String: Any], enabled: Bool) -> V2CallResult {
        _ = (params, enabled)
        return .err(code: "unsupported", message: "Automation is disabled in cmuxlite", data: nil)
    }

    nonisolated func v2AutomationLogs(params: [String: Any]) -> V2CallResult {
        _ = params
        return .err(code: "unsupported", message: "Automation is disabled in cmuxlite", data: nil)
    }

    nonisolated func v2AutomationReload() -> V2CallResult {
        .err(code: "unsupported", message: "Automation is disabled in cmuxlite", data: nil)
    }
}
