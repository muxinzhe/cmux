import Foundation
import Observation

// MARK: - Sidebar Unread Snapshot

struct SidebarWorkspaceUnreadSummary: Equatable, Sendable {
    var unreadCount: Int
    var latestNotificationText: String?
    var latestNotificationId: UUID?
    var latestNotificationCreatedAt: Date?
    var hasLatestNotification: Bool

    init(
        unreadCount: Int,
        latestNotificationText: String?,
        latestNotificationId: UUID? = nil,
        latestNotificationCreatedAt: Date? = nil,
        hasLatestNotification: Bool = false
    ) {
        self.unreadCount = unreadCount
        self.latestNotificationText = latestNotificationText
        self.latestNotificationId = latestNotificationId
        self.latestNotificationCreatedAt = latestNotificationCreatedAt
        self.hasLatestNotification = hasLatestNotification
    }
}

struct SidebarSurfaceUnreadKey: Hashable, Sendable {
    var workspaceId: UUID
    var surfaceId: UUID?

    init(workspaceId: UUID, surfaceId: UUID?) {
        self.workspaceId = workspaceId
        self.surfaceId = surfaceId
    }
}

struct SidebarUnreadSnapshot: Equatable, Sendable {
    let totalUnreadCount: Int
    let summaryByWorkspaceId: [UUID: SidebarWorkspaceUnreadSummary]
    let unreadSurfaceKeys: Set<SidebarSurfaceUnreadKey>
    let focusedReadIndicatorByWorkspaceId: [UUID: UUID]
    let manualUnreadWorkspaceIds: Set<UUID>

    init(
        totalUnreadCount: Int = 0,
        summaryByWorkspaceId: [UUID: SidebarWorkspaceUnreadSummary] = [:],
        unreadSurfaceKeys: Set<SidebarSurfaceUnreadKey> = [],
        focusedReadIndicatorByWorkspaceId: [UUID: UUID] = [:],
        manualUnreadWorkspaceIds: Set<UUID> = []
    ) {
        self.totalUnreadCount = totalUnreadCount
        self.summaryByWorkspaceId = summaryByWorkspaceId
        self.unreadSurfaceKeys = unreadSurfaceKeys
        self.focusedReadIndicatorByWorkspaceId = focusedReadIndicatorByWorkspaceId
        self.manualUnreadWorkspaceIds = manualUnreadWorkspaceIds
    }

    func summary(forWorkspaceId id: UUID) -> SidebarWorkspaceUnreadSummary {
        summaryByWorkspaceId[id] ?? SidebarWorkspaceUnreadSummary(unreadCount: 0, latestNotificationText: nil)
    }

    func unreadCount(forWorkspaceId id: UUID) -> Int {
        summary(forWorkspaceId: id).unreadCount
    }

    func hasUnreadNotification(forWorkspaceId workspaceId: UUID, surfaceId: UUID?) -> Bool {
        if let surfaceId {
            return unreadSurfaceKeys.contains(SidebarSurfaceUnreadKey(workspaceId: workspaceId, surfaceId: surfaceId))
        }
        return unreadCount(forWorkspaceId: workspaceId) > 0
    }

    func hasVisibleNotificationIndicator(forWorkspaceId workspaceId: UUID, surfaceId: UUID?) -> Bool {
        if hasUnreadNotification(forWorkspaceId: workspaceId, surfaceId: surfaceId) {
            return true
        }
        if let surfaceId, focusedReadIndicatorByWorkspaceId[workspaceId] == surfaceId {
            return true
        }
        return false
    }

    func canMarkWorkspaceRead(forWorkspaceIds ids: [UUID]) -> Bool {
        ids.contains { unreadCount(forWorkspaceId: $0) > 0 || manualUnreadWorkspaceIds.contains($0) }
    }

    func canMarkWorkspaceUnread(forWorkspaceIds ids: [UUID]) -> Bool {
        ids.contains { unreadCount(forWorkspaceId: $0) == 0 && !manualUnreadWorkspaceIds.contains($0) }
    }

    func hasManualUnread(forWorkspaceId id: UUID) -> Bool {
        manualUnreadWorkspaceIds.contains(id)
    }
}

struct SidebarSurfaceUnreadProjection: Equatable, Sendable {
    let ownerId: UUID
    let unreadSurfaceIds: Set<UUID>
    let focusedReadIndicatorSurfaceId: UUID?

    func hasVisibleIndicator(surfaceId: UUID) -> Bool {
        unreadSurfaceIds.contains(surfaceId) || focusedReadIndicatorSurfaceId == surfaceId
    }
}

// MARK: - Observation Tokens

@MainActor
final class SidebarUnreadObservation {
    private var onCancel: (() -> Void)?

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    func cancel() {
        onCancel?()
        onCancel = nil
    }

    deinit {
        let cancel = onCancel
        if let cancel {
            Task { @MainActor in cancel() }
        }
    }
}

typealias SurfaceAttentionObservation = SidebarUnreadObservation

// MARK: - SidebarUnreadModel

@MainActor
@Observable
final class SidebarUnreadModel {
    private(set) var snapshot: SidebarUnreadSnapshot = SidebarUnreadSnapshot()

    var totalUnreadCount: Int { snapshot.totalUnreadCount }
    var unreadSurfaceKeys: Set<SidebarSurfaceUnreadKey> { snapshot.unreadSurfaceKeys }

    @ObservationIgnored private var summaryObservers: [UUID: (SidebarUnreadSnapshot) -> Bool] = [:]
    @ObservationIgnored private var surfaceObservers: [UUID: (UUID, (SidebarSurfaceUnreadProjection) -> Bool)] = [:]
    @ObservationIgnored private var manualUnreadSurfacesByOwner: [UUID: Set<UUID>] = [:]

    func replace(with next: SidebarUnreadSnapshot, manualUnreadSurfacesByOwner: [UUID: Set<UUID>] = [:]) {
        let surfacesChanged = self.manualUnreadSurfacesByOwner != manualUnreadSurfacesByOwner
        let snapshotChanged = self.snapshot != next
        guard snapshotChanged || surfacesChanged else { return }

        let previous = self.snapshot
        let previousManual = self.manualUnreadSurfacesByOwner
        self.snapshot = next
        self.manualUnreadSurfacesByOwner = manualUnreadSurfacesByOwner

        if snapshotChanged {
            var stale: [UUID] = []
            for (id, notify) in summaryObservers {
                if !notify(next) { stale.append(id) }
            }
            for id in stale { summaryObservers.removeValue(forKey: id) }
        }

        if snapshotChanged || surfacesChanged {
            var stale: [UUID] = []
            for (id, entry) in surfaceObservers {
                let ownerId = entry.0
                let oldProjection = Self.projection(forOwnerId: ownerId, snapshot: previous, manualByOwner: previousManual)
                let newProjection = Self.projection(forOwnerId: ownerId, snapshot: next, manualByOwner: manualUnreadSurfacesByOwner)
                if oldProjection != newProjection {
                    if !entry.1(newProjection) { stale.append(id) }
                }
            }
            for id in stale { surfaceObservers.removeValue(forKey: id) }
        }
    }

    func canMarkWorkspaceRead(forWorkspaceIds ids: [UUID]) -> Bool {
        snapshot.canMarkWorkspaceRead(forWorkspaceIds: ids)
    }

    func canMarkWorkspaceUnread(forWorkspaceIds ids: [UUID]) -> Bool {
        snapshot.canMarkWorkspaceUnread(forWorkspaceIds: ids)
    }

    func surfaceProjection(forOwnerId ownerId: UUID) -> SidebarSurfaceUnreadProjection {
        Self.projection(forOwnerId: ownerId, snapshot: snapshot, manualByOwner: manualUnreadSurfacesByOwner)
    }

    func observeSummaryChanges<Owner: AnyObject>(
        owner: Owner,
        _ receive: @escaping @MainActor (Owner, SidebarUnreadSnapshot) -> Void
    ) -> SidebarUnreadObservation {
        let id = UUID()
        summaryObservers[id] = { [weak owner] snap in
            guard let owner else { return false }
            receive(owner, snap)
            return true
        }
        return SidebarUnreadObservation { [weak self] in
            self?.summaryObservers.removeValue(forKey: id)
        }
    }

    func observeSurfaceChanges<Owner: AnyObject>(
        forOwnerId ownerId: UUID,
        owner: Owner,
        _ receive: @escaping @MainActor (Owner, SidebarSurfaceUnreadProjection) -> Void
    ) -> SidebarUnreadObservation {
        let id = UUID()
        surfaceObservers[id] = (ownerId, { [weak owner] projection in
            guard let owner else { return false }
            receive(owner, projection)
            return true
        })
        return SidebarUnreadObservation { [weak self] in
            self?.surfaceObservers.removeValue(forKey: id)
        }
    }

    private static func projection(
        forOwnerId ownerId: UUID,
        snapshot: SidebarUnreadSnapshot,
        manualByOwner: [UUID: Set<UUID>]
    ) -> SidebarSurfaceUnreadProjection {
        var ids = manualByOwner[ownerId] ?? []
        for key in snapshot.unreadSurfaceKeys where key.workspaceId == ownerId {
            if let surfaceId = key.surfaceId {
                ids.insert(surfaceId)
            }
        }
        return SidebarSurfaceUnreadProjection(
            ownerId: ownerId,
            unreadSurfaceIds: ids,
            focusedReadIndicatorSurfaceId: snapshot.focusedReadIndicatorByWorkspaceId[ownerId]
        )
    }
}

// MARK: - WorkspacePanelUnreadModel & SurfaceAttentionModel

@MainActor
@Observable
final class WorkspacePanelUnreadModel {
    private(set) var panelIds: Set<UUID>
    var restoredIndicators: [UUID: RestoredPanelUnreadIndicator] = [:]
    var restoredPanelIds: Set<UUID> { Set(restoredIndicators.keys) }

    init(panelIds: Set<UUID> = []) {
        self.panelIds = panelIds
    }

    @discardableResult
    func replace(with panelIds: Set<UUID>) -> Bool {
        guard self.panelIds != panelIds else { return false }
        self.panelIds = panelIds
        return true
    }
}

@MainActor
@Observable
final class SurfaceAttentionModel {
    private(set) var surfaceIds: Set<UUID>
    @ObservationIgnored private var observers: [UUID: (Set<UUID>) -> Bool] = [:]

    init(surfaceIds: Set<UUID> = []) {
        self.surfaceIds = surfaceIds
    }

    @discardableResult
    func setAttention(_ isActive: Bool, forSurfaceId surfaceId: UUID) -> Bool {
        var next = surfaceIds
        if isActive { next.insert(surfaceId) } else { next.remove(surfaceId) }
        return replace(with: next)
    }

    @discardableResult
    func replace(with surfaceIds: Set<UUID>) -> Bool {
        guard self.surfaceIds != surfaceIds else { return false }
        self.surfaceIds = surfaceIds
        var stale: [UUID] = []
        for (id, notify) in observers {
            if !notify(surfaceIds) { stale.append(id) }
        }
        for id in stale { observers.removeValue(forKey: id) }
        return true
    }

    func observeChanges<Owner: AnyObject>(
        owner: Owner,
        _ receive: @escaping @MainActor (Owner, Set<UUID>) -> Void
    ) -> SurfaceAttentionObservation {
        let id = UUID()
        observers[id] = { [weak owner] ids in
            guard let owner else { return false }
            receive(owner, ids)
            return true
        }
        return SurfaceAttentionObservation { [weak self] in
            self?.observers.removeValue(forKey: id)
        }
    }
}
