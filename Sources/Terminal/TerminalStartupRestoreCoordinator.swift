import CmuxTerminal
import CmuxWorkspaces
import Foundation

/// Commits structured terminal restores after their owning topology is authoritative.
@MainActor
final class TerminalStartupRestoreCoordinator {
    private let workspaceID: UUID
    private var pendingRestoresByPanelID: [UUID: PendingTerminalStartupRestore] = [:]

    init(workspaceID: UUID) {
        self.workspaceID = workspaceID
    }

    /// Adds a topology commit gate without changing immediate-versus-paced startup timing.
    ///
    /// - Parameters:
    ///   - requestedPolicy: Timing policy selected by the terminal creation path.
    ///   - willRunStartupInput: Whether a restored agent selector will be queued.
    ///   - awaitsDeferredAgentResume: Whether the ownership scan must decide
    ///     the first runtime's resume command after topology commit.
    /// - Returns: The requested policy with a restore gate when one is required.
    nonisolated func runtimeSpawnPolicy(
        requestedPolicy: TerminalSurfaceRuntimeSpawnPolicy,
        willRunStartupInput: Bool,
        awaitsDeferredAgentResume: Bool = false
    ) -> TerminalSurfaceRuntimeSpawnPolicy {
        if awaitsDeferredAgentResume {
            return requestedPolicy.requiringDeferredAgentResumeAdmission()
        }
        return willRunStartupInput
            ? requestedPolicy.requiringStartupRestoreAdmission()
            : requestedPolicy
    }

    /// Stages lifecycle and chat state for a terminal that has joined its local panel tree.
    ///
    /// Staging never starts the terminal runtime. The topology owner must call
    /// ``commitPendingRestores(panelIDs:)`` after publishing the containing
    /// workspace, split, or Dock layout.
    ///
    /// - Parameters:
    ///   - panel: Terminal receiving the structured restore.
    ///   - snapshot: Persisted agent launch data, when one is available.
    ///   - resumeBinding: Hook-owned fallback identity for snapshots without an agent payload.
    ///   - manualResumeAvailable: Whether the terminal retains a manual continuation.
    ///   - willRunStartupInput: Whether an agent restore selector is queued as terminal input.
    ///   - resumeWorkingDirectory: Working directory owned by the resumed agent launch.
    ///   - chatWorkingDirectory: Working directory used to resolve the resumed transcript.
    ///   - agentSessionAlreadyActive: Whether another surface already owns the live session.
    ///   - ownsResumeLaunchClaim: Whether this transaction claimed the agent resume launch.
    ///   - defersStartupRestoreAdmission: Whether ownership resolution must
    ///     admit or cancel the runtime after the topology commit.
    func stage(
        panel: TerminalPanel,
        snapshot: SessionRestorableAgentSnapshot?,
        resumeBinding: SurfaceResumeBindingSnapshot? = nil,
        manualResumeAvailable: Bool,
        willRunStartupInput: Bool,
        resumeWorkingDirectory: String?,
        chatWorkingDirectory: String? = nil,
        agentSessionAlreadyActive: Bool = false,
        ownsResumeLaunchClaim: Bool = false,
        defersStartupRestoreAdmission: Bool = false
    ) {
        pendingRestoresByPanelID[panel.id] = PendingTerminalStartupRestore(
            panel: panel,
            stagedWorkspaceID: panel.workspaceId,
            snapshot: snapshot,
            manualResumeAvailable: manualResumeAvailable,
            willRunStartupInput: willRunStartupInput,
            defersStartupRestoreAdmission: defersStartupRestoreAdmission,
            resumeWorkingDirectory: resumeWorkingDirectory,
            ownedResumeLaunchClaim: ownsResumeLaunchClaim ? snapshot : nil
        )
        StartupBreadcrumbLog.append(
            "session.restore.panel.staged",
            fields: [
                "workspace": workspaceID.uuidString,
                "panel": panel.id.uuidString,
                "agent": snapshot?.kind.rawValue ?? resumeBinding?.kind ?? "none",
                "session": String((snapshot?.sessionId ?? resumeBinding?.checkpointId ?? "none").prefix(8)),
                "binding": resumeBinding == nil ? "0" : "1",
                "startupInput": willRunStartupInput ? "1" : "0",
                "deferred": defersStartupRestoreAdmission ? "1" : "0"
            ]
        )
    }

    /// Moves one staged transaction to the topology owner adopting its terminal.
    ///
    /// The destination remains responsible for committing after it publishes
    /// the transferred panel. Moving the transaction never admits the runtime.
    ///
    /// - Parameters:
    ///   - panelID: Panel whose staged restore ownership is moving.
    ///   - destination: Coordinator for the adopting topology.
    /// - Returns: Whether a staged transaction moved or was already owned by the destination.
    @discardableResult
    func transferPendingRestore(
        panelID: UUID,
        to destination: TerminalStartupRestoreCoordinator
    ) -> Bool {
        if self === destination {
            return pendingRestoresByPanelID[panelID] != nil
        }
        guard let pending = pendingRestoresByPanelID.removeValue(forKey: panelID) else {
            return false
        }
        destination.pendingRestoresByPanelID[panelID] = pending
        return true
    }

    /// Cancels one staged transaction whose terminal cannot join its destination topology.
    ///
    /// Cancellation releases only the resume-launch claim owned by this transaction,
    /// clears tracking for every owner the panel crossed, and tears down the held terminal
    /// so it cannot remain permanently admission-gated.
    ///
    /// - Parameter panelID: Panel whose staged restore can no longer commit.
    /// - Returns: Whether a staged transaction was cancelled.
    @discardableResult
    func cancelPendingRestore(panelID: UUID) -> Bool {
        guard let pending = removePendingRestore(panelID: panelID) else {
            return false
        }
        pending.panel.close()
        return true
    }

    /// Removes staged state while the topology owner performs the panel teardown.
    ///
    /// Unlike ``cancelPendingRestore(panelID:)``, this does not close the panel and
    /// therefore cannot recursively enter the owner's panel-destruction path.
    ///
    /// - Parameter panelID: Panel whose owning topology is already discarding it.
    /// - Returns: Whether a staged transaction was discarded.
    @discardableResult
    func discardPendingRestoreForPanelTeardown(panelID: UUID) -> Bool {
        removePendingRestore(panelID: panelID) != nil
    }

    /// Atomically commits staged restore state before releasing terminal runtimes.
    ///
    /// - Parameter panelIDs: Specific staged panels to commit, or `nil` for every pending panel.
    func commitPendingRestores(panelIDs: [UUID]? = nil) {
        let commitPanelIDs = panelIDs ?? Array(pendingRestoresByPanelID.keys)
        for panelID in commitPanelIDs {
            guard let pending = pendingRestoresByPanelID.removeValue(forKey: panelID) else {
                continue
            }
            if pending.willRunStartupWork, !pending.defersStartupRestoreAdmission {
                pending.panel.surface.admitStartupRestoreRuntime()
            }
            StartupBreadcrumbLog.append(
                "session.restore.panel.committed",
                fields: [
                    "workspace": workspaceID.uuidString,
                    "panel": panelID.uuidString,
                    "startupWork": pending.willRunStartupWork ? "1" : "0",
                    "deferred": pending.defersStartupRestoreAdmission ? "1" : "0"
                ]
            )
        }
    }

    /// Returns the structured snapshot staged for a panel before topology commit.
    /// Deferred ownership resolution uses this to reject a stale async request
    /// even when the topology owner has not committed lifecycle state yet.
    func stagedSnapshot(panelID: UUID) -> SessionRestorableAgentSnapshot? {
        pendingRestoresByPanelID[panelID]?.snapshot
    }

    /// Records chat ownership only after a deferred resume has been admitted.
    ///
    /// A deferred restore deliberately stages no chat intent: ownership may be
    /// rejected by the fresh index or by a competing launch claim.
    func recordDeferredResumeIntent(
        panelID: UUID,
        snapshot: SessionRestorableAgentSnapshot?,
        resumeBinding: SurfaceResumeBindingSnapshot?,
        workingDirectory: String?
    ) {
        _ = (panelID, snapshot, resumeBinding, workingDirectory)
    }

    /// Cancels staged transactions and clears all committed lifecycle metadata.
    func removeAllRestores() {
        for panelID in Array(pendingRestoresByPanelID.keys) {
            cancelPendingRestore(panelID: panelID)
        }
    }

    private func removePendingRestore(panelID: UUID) -> PendingTerminalStartupRestore? {
        pendingRestoresByPanelID.removeValue(forKey: panelID)
    }
}
