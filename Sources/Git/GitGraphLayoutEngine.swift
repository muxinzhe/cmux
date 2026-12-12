import Foundation
import SwiftUI

/// A rail segment connecting row `i`'s center (`fromColumn`) to row `i+1`'s center (`toColumn`).
/// Row `i` renders the bottom half (`midY -> rowHeight`) and row `i+1` renders the top half
/// (`0 -> midY`) using exact de Casteljau subdivision, guaranteeing C∞ smoothness across row seams.
struct GitGraphRail: Equatable, Hashable, Sendable {
    let fromColumn: Int
    let toColumn: Int
    let colorIndex: Int
}

struct GitGraphRowLayout: Identifiable, Equatable, Sendable {
    let commit: GitGraphCommit
    let column: Int
    let colorIndex: Int
    /// Segments entering this row from the top boundary (`y = 0 -> midY`).
    /// Identical to the previous row's `outgoingRails`.
    let incomingRails: [GitGraphRail]
    /// Segments leaving this row toward the bottom boundary (`y = midY -> rowHeight`).
    /// Identical to the next row's `incomingRails`.
    let outgoingRails: [GitGraphRail]
    let maxLaneCount: Int

    var id: String { commit.id }
}

/// Computes compact, dynamically shifting commit-graph lanes matching `mhutchie/vscode-git-graph`:
/// - Active lanes have no empty holes; when a branch closes into its parent commit, lanes to its
///   right smoothly S-curve leftward to fill the freed column.
/// - Every transition between row `i` and row `i+1` is shared identically between
///   `rows[i].outgoingRails` and `rows[i+1].incomingRails`.
/// - Leftmost lane always wins on convergence, keeping the main trunk anchored at Column 0.
enum GitGraphLayoutEngine {
    /// Classic `vscode-git-graph` 8-color branch palette.
    static let palette: [Color] = [
        Color(red: 0.00, green: 0.522, blue: 0.851), // #0085d9 blue
        Color(red: 0.851, green: 0.00, blue: 0.561), // #d9008f magenta
        Color(red: 0.00, green: 0.851, blue: 0.039), // #00d90a green
        Color(red: 0.851, green: 0.522, blue: 0.00), // #d98500 orange
        Color(red: 0.639, green: 0.00, blue: 0.851), // #a300d9 purple
        Color(red: 0.949, green: 0.220, blue: 0.220), // #f23838 red
        Color(red: 0.00, green: 0.820, blue: 0.780), // #00d1c7 teal
        Color(red: 0.882, green: 0.220, blue: 0.910), // #e138e8 violet
    ]

    static func color(for index: Int) -> Color {
        let count = palette.count
        guard count > 0 else { return .accentColor }
        let normalized = ((index % count) + count) % count
        return palette[normalized]
    }

    private struct ActiveLane {
        var expectedHash: String
        var colorIndex: Int
    }

    private struct PendingOutgoing {
        var fromColumn: Int
        var expectedHash: String
        var colorIndex: Int
    }

    static func computeLayout(commits: [GitGraphCommit]) -> [GitGraphRowLayout] {
        guard !commits.isEmpty else { return [] }

        var activeLanes: [ActiveLane] = []
        var nextColorIndex = 0
        var rows: [GitGraphRowLayout] = []
        rows.reserveCapacity(commits.count)
        var globalMaxLanes = 1
        var incomingForCurrentRow: [GitGraphRail] = []

        func allocateColor(inUse: Set<Int>) -> Int {
            // Reuse freed colors cleanly like vscode-git-graph (e.g. col 1 reuses magenta/green
            // once previous PR branches close), cycling monotonically when all 8 are active.
            for candidate in 0..<palette.count where !inUse.contains(candidate) {
                return candidate
            }
            let color = nextColorIndex
            nextColorIndex += 1
            return color
        }

        for idx in commits.indices {
            let commit = commits[idx]
            let nextCommit = idx + 1 < commits.count ? commits[idx + 1] : nil

            // 1. Locate this commit in `activeLanes` (compact array; if a duplicate somehow
            //    exists, leftmost owns it).
            let commitColumn: Int
            let commitColorIndex: Int

            if let existingCol = activeLanes.firstIndex(where: { $0.expectedHash == commit.id }) {
                commitColumn = existingCol
                commitColorIndex = activeLanes[existingCol].colorIndex
            } else {
                // New branch tip (e.g. HEAD or a second unmerged branch head).
                let used = Set(activeLanes.map { $0.colorIndex % palette.count })
                commitColorIndex = allocateColor(inUse: used)
                commitColumn = activeLanes.count
                activeLanes.append(ActiveLane(expectedHash: commit.id, colorIndex: commitColorIndex))
            }

            // 2. Build the list of outgoing rays leaving row `idx` (each anchored at its `fromColumn`).
            var pending: [PendingOutgoing] = []
            pending.reserveCapacity(activeLanes.count + max(0, commit.parents.count - 1))

            for (col, lane) in activeLanes.enumerated() {
                if col == commitColumn {
                    if let firstParent = commit.parents.first {
                        pending.append(PendingOutgoing(
                            fromColumn: commitColumn,
                            expectedHash: firstParent,
                            colorIndex: commitColorIndex
                        ))
                    }
                    // If root commit (parents.isEmpty), this lane terminates cleanly.
                } else {
                    pending.append(PendingOutgoing(
                        fromColumn: col,
                        expectedHash: lane.expectedHash,
                        colorIndex: lane.colorIndex
                    ))
                }
            }

            // Additional merge parents open new lanes to the right of existing lanes.
            if commit.parents.count > 1 {
                var usedColors = Set(pending.map { $0.colorIndex % palette.count })
                for parentHash in commit.parents.dropFirst() {
                    let branchColor = allocateColor(inUse: usedColors)
                    usedColors.insert(branchColor % palette.count)
                    pending.append(PendingOutgoing(
                        fromColumn: commitColumn,
                        expectedHash: parentHash,
                        colorIndex: branchColor
                    ))
                }
            }

            // 3. Determine exact target columns for row `idx + 1`, compacting closed lanes
            //    so branches smoothly shift left whenever a lane converges into `nextCommit`!
            var outgoingRails: [GitGraphRail] = []
            var nextActiveLanes: [ActiveLane] = []

            if let nextCommit {
                // Find all pending rays that converge onto `nextCommit`.
                let convergingIndices = pending.indices.filter { pending[$0].expectedHash == nextCommit.id }
                let primaryPendingIndex = convergingIndices.first
                var primaryAssignedColumn: Int?

                // First pass: assign compact columns to every surviving ray (all non-converging
                // rays plus the leftmost converging ray).
                var targetColumnByPendingIndex: [Int: Int] = [:]
                for pIdx in pending.indices {
                    if let primary = primaryPendingIndex, pIdx != primary, convergingIndices.contains(pIdx) {
                        // This ray converges into `primary`; assign its column in pass 2.
                        continue
                    }
                    let assignedCol = nextActiveLanes.count
                    targetColumnByPendingIndex[pIdx] = assignedCol
                    if pIdx == primaryPendingIndex {
                        primaryAssignedColumn = assignedCol
                    }
                    nextActiveLanes.append(ActiveLane(
                        expectedHash: pending[pIdx].expectedHash,
                        colorIndex: pending[pIdx].colorIndex
                    ))
                }

                // Second pass: route secondary converging rays directly into `primaryAssignedColumn`.
                if let primaryCol = primaryAssignedColumn {
                    for pIdx in convergingIndices where pIdx != primaryPendingIndex {
                        targetColumnByPendingIndex[pIdx] = primaryCol
                    }
                }

                for pIdx in pending.indices {
                    if let toCol = targetColumnByPendingIndex[pIdx] {
                        outgoingRails.append(GitGraphRail(
                            fromColumn: pending[pIdx].fromColumn,
                            toColumn: toCol,
                            colorIndex: pending[pIdx].colorIndex
                        ))
                    }
                }
            } else {
                // Last loaded row: emit straight downward stubs for open parent lanes.
                for pIdx in pending.indices {
                    let toCol = nextActiveLanes.count
                    nextActiveLanes.append(ActiveLane(
                        expectedHash: pending[pIdx].expectedHash,
                        colorIndex: pending[pIdx].colorIndex
                    ))
                    outgoingRails.append(GitGraphRail(
                        fromColumn: pending[pIdx].fromColumn,
                        toColumn: toCol,
                        colorIndex: pending[pIdx].colorIndex
                    ))
                }
            }

            let rowPeakColumns = max(
                commitColumn + 1,
                activeLanes.count,
                nextActiveLanes.count,
                (incomingForCurrentRow.map { max($0.fromColumn, $0.toColumn) }.max() ?? 0) + 1,
                (outgoingRails.map { max($0.fromColumn, $0.toColumn) }.max() ?? 0) + 1
            )
            globalMaxLanes = max(globalMaxLanes, rowPeakColumns)

            rows.append(GitGraphRowLayout(
                commit: commit,
                column: commitColumn,
                colorIndex: commitColorIndex,
                incomingRails: incomingForCurrentRow,
                outgoingRails: outgoingRails,
                maxLaneCount: rowPeakColumns
            ))

            activeLanes = nextActiveLanes
            incomingForCurrentRow = outgoingRails
        }

        let cappedMax = min(max(globalMaxLanes, 1), 12)
        return rows.map { row in
            GitGraphRowLayout(
                commit: row.commit,
                column: row.column,
                colorIndex: row.colorIndex,
                incomingRails: row.incomingRails,
                outgoingRails: row.outgoingRails,
                maxLaneCount: max(row.maxLaneCount, cappedMax)
            )
        }
    }
}
