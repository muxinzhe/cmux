public import Foundation

/// The live surface a hook completion should address.
public struct AgentDeliveryTargetCandidate: Equatable, Sendable {
    public let workspaceId: UUID
    public let surfaceId: UUID

    public init(workspaceId: UUID, surfaceId: UUID) {
        self.workspaceId = workspaceId
        self.surfaceId = surfaceId
    }
}

/// The process scope recovered from the exact process being resolved.
public struct CmuxTopProcessScope: Sendable, Equatable {
    public let workspaceID: UUID?
    public let surfaceID: UUID?
    public let attributionReason: String

    public init(workspaceID: UUID?, surfaceID: UUID?, attributionReason: String) {
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.attributionReason = attributionReason
    }
}

/// A PID plus birth time, used to reject evidence after PID reuse.
public struct CmuxTopProcessScopeCacheKey: Hashable, Sendable {
    public let pid: Int
    public let startSeconds: Int
    public let startMicroseconds: Int

    public init(pid: Int, startSeconds: Int, startMicroseconds: Int) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }
}

/// Immutable process facts collected before a MainActor ownership lookup.
public struct AgentDeliveryProcessEvidence: Sendable, Equatable {
    public let isLive: Bool
    public let identityValidated: Bool
    public let ttyDevice: Int64?
    public let scope: CmuxTopProcessScope?
    public let scopeCacheKey: CmuxTopProcessScopeCacheKey?

    public init(
        isLive: Bool,
        identityValidated: Bool = false,
        ttyDevice: Int64?,
        scope: CmuxTopProcessScope?,
        scopeCacheKey: CmuxTopProcessScopeCacheKey?
    ) {
        self.isLive = isLive
        self.identityValidated = identityValidated
        self.ttyDevice = ttyDevice
        self.scope = scope
        self.scopeCacheKey = scopeCacheKey
    }
}

/// Selects how a PID claim is trusted during delivery resolution.
public enum AgentProcessBindingResolution: String, Sendable {
    case corroborated
    case controllingTTY = "controlling_tty"
}

/// Selects the authenticated source for a remote TTY claim.
public enum AgentTTYBindingResolution: String, Sendable {
    case reportedTTY = "reported_tty"
}

/// Abstracts process inspection from the pure delivery rules and AppKit state.
public protocol AgentDeliveryProcessInspector: Sendable {
    nonisolated func inspect(
        pid: Int32,
        resolution: AgentProcessBindingResolution
    ) -> AgentDeliveryProcessEvidence
}

public func agentDeliveryTargetCombining(
    ttyTarget: AgentDeliveryTargetCandidate?,
    envTarget: AgentDeliveryTargetCandidate?,
    resolution: AgentProcessBindingResolution = .corroborated
) -> AgentDeliveryTargetCandidate? {
    if resolution == .controllingTTY { return ttyTarget }
    guard let ttyTarget else { return envTarget }
    if let envTarget, envTarget.surfaceId != ttyTarget.surfaceId { return nil }
    return ttyTarget
}

public func agentDeliveryTargetMatchingTTYDevice(
    _ ttyDevice: Int64,
    surfaceTTYDevices: [(workspaceId: UUID, surfaceId: UUID, ttyDevice: Int64)]
) -> AgentDeliveryTargetCandidate? {
    let matches = surfaceTTYDevices.filter { $0.ttyDevice == ttyDevice }
    guard let first = matches.first,
          matches.allSatisfy({ $0.workspaceId == first.workspaceId && $0.surfaceId == first.surfaceId }) else {
        return nil
    }
    return AgentDeliveryTargetCandidate(workspaceId: first.workspaceId, surfaceId: first.surfaceId)
}

public func agentDeliveryEvidenceMatchesProcess(
    _ evidence: AgentDeliveryProcessEvidence,
    currentScopeCacheKey: CmuxTopProcessScopeCacheKey?
) -> Bool {
    evidence.isLive
        && evidence.identityValidated
        && evidence.scopeCacheKey != nil
        && evidence.scopeCacheKey == currentScopeCacheKey
}
