import CmuxTerminal
import Foundation

extension TerminalController {
    @MainActor
    func noteAcceptedAgentInput(surfaceID: UUID, at: Date = Date()) {
        _ = (surfaceID, at)
    }
}

extension TerminalSurface.TextSendResult {
    var inputSendResult: TerminalSurface.InputSendResult {
        switch self {
        case .sent: .sent
        case .queued: .queued
        case .inputQueueFull: .inputQueueFull
        case .surfaceUnavailable: .surfaceUnavailable
        case .processExited: .processExited
        }
    }
}
