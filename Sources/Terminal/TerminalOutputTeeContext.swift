import CmuxTerminalCore
import Foundation

/// Per-surface state owned by libghostty's PTY read callback.
final class TerminalOutputTeeContext: @unchecked Sendable {
    let workspaceID: UUID
    let surfaceID: UUID
    /// Set on every PTY read; cleared by the scrollback checkpoint that captures this surface.
    let scrollbackCheckpointFlags: TerminalScrollbackOutputFlags

    init(
        workspaceID: UUID,
        surfaceID: UUID,
        agentDefinitions: [CmuxTaskManagerCodingAgentDefinition] = [],
        scrollbackCheckpointFlags: TerminalScrollbackOutputFlags
    ) {
        _ = agentDefinitions
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.scrollbackCheckpointFlags = scrollbackCheckpointFlags
    }

    func consume(_ bytes: UnsafeBufferPointer<UInt8>) {
        _ = bytes
    }
}
