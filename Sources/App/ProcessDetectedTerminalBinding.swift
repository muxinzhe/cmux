import Foundation

/// Picks the process-detected resume binding for one foreground terminal
/// process: a tmux client or an interactive SSH session.
enum ProcessDetectedTerminalBinding {
    static func binding(
        processName: String,
        processPath: String?,
        processArguments: CmuxTopProcessArguments,
        capturedAt: TimeInterval
    ) -> SurfaceResumeBindingSnapshot? {
        let arguments = processArguments.arguments
        let environment = processArguments.environment
        if let tmuxBinding = TmuxResumeParser.binding(
            processName: processName,
            processPath: processPath,
            arguments: arguments,
            environment: environment,
            capturedAt: capturedAt
        ) {
            return tmuxBinding
        }
        return TerminalSSHSessionDetector.resumeBinding(
            processName: processName,
            processPath: processPath,
            arguments: arguments,
            environment: environment,
            capturedAt: capturedAt
        )
    }
}
