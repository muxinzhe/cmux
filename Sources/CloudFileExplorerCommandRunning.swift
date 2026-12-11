import CmuxRemoteTuiLink
import Foundation

struct VMExecResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int
}

/// Runs one command on a Cloud VM (disabled in cmuxlite).
protocol CloudFileExplorerCommandRunning: Sendable {
    nonisolated func run(vmID: String, command: String, timeoutMs: Int) async throws -> VMExecResult
}

struct DisabledCloudFileExplorerCommandRunner: CloudFileExplorerCommandRunning {
    nonisolated func run(vmID: String, command: String, timeoutMs: Int) async throws -> VMExecResult {
        _ = (vmID, command, timeoutMs)
        throw VMClientError.cloudMachinesDisabled
    }
}
