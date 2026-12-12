import Foundation
import SwiftUI

enum GitPorcelainCode: String, Equatable, Hashable, Sendable {
    case none = " "
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case copied = "C"
    case updatedButUnmerged = "U"
    case typeChanged = "T"
    case untracked = "?"

    init(character: Character) {
        self = GitPorcelainCode(rawValue: String(character)) ?? .none
    }

    var badgeText: String {
        switch self {
        case .none: return ""
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .updatedButUnmerged: return "U"
        case .typeChanged: return "T"
        case .untracked: return "U"
        }
    }

    var color: Color {
        switch self {
        case .none:
            return .secondary
        case .modified, .typeChanged:
            return Color(red: 0.89, green: 0.72, blue: 0.35)
        case .added, .untracked:
            return Color(red: 0.45, green: 0.79, blue: 0.57)
        case .deleted:
            return Color(red: 0.94, green: 0.36, blue: 0.36)
        case .renamed, .copied:
            return Color(red: 0.45, green: 0.75, blue: 0.96)
        case .updatedButUnmerged:
            return Color(red: 0.95, green: 0.55, blue: 0.25)
        }
    }
}

enum GitChangeSection: String, Equatable, Hashable, Sendable {
    case mergeConflicts
    case staged
    case unstaged
}

struct GitChangeEntry: Identifiable, Equatable, Hashable, Sendable {
    let path: String
    let originalPath: String?
    let indexStatus: GitPorcelainCode
    let workTreeStatus: GitPorcelainCode
    let section: GitChangeSection

    var id: String {
        "\(section.rawValue):\(path)"
    }

    var isStaged: Bool {
        section == .staged
    }

    var isUntracked: Bool {
        indexStatus == .untracked && workTreeStatus == .untracked
    }

    var isConflicted: Bool {
        section == .mergeConflicts
    }

    var displayCode: GitPorcelainCode {
        switch section {
        case .mergeConflicts:
            return .updatedButUnmerged
        case .staged:
            return indexStatus != .none ? indexStatus : workTreeStatus
        case .unstaged:
            if isUntracked { return .untracked }
            return workTreeStatus != .none ? workTreeStatus : indexStatus
        }
    }

    var displayFileName: String {
        (path as NSString).lastPathComponent
    }

    var displayDirectory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    var displaySubtitle: String {
        if let originalPath, !originalPath.isEmpty {
            return "\(originalPath) → \(displayDirectory.isEmpty ? displayFileName : path)"
        }
        return displayDirectory
    }
}

struct GitBranchInfo: Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let isRemote: Bool
    let isCurrent: Bool
    let upstream: String?

    var id: String {
        (isRemote ? "remote:" : "local:") + name
    }
}

struct GitStashEntry: Identifiable, Equatable, Hashable, Sendable {
    let index: Int
    let refName: String
    let message: String
    let relativeDate: String

    var id: String { refName }
}

struct GitSubmoduleInfo: Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let path: String
    let shortHash: String
    let describe: String?
    let isModified: Bool

    var id: String { path }

    var displayRef: String {
        if let describe, !describe.isEmpty {
            return describe
        }
        return shortHash
    }
}

struct GitRepoSummary: Equatable, Sendable {
    let repoRoot: String
    let repoName: String
    let branchName: String
    let isDetachedHead: Bool
    let upstream: String?
    let ahead: Int
    let behind: Int
    let localBranches: [GitBranchInfo]
    let remoteBranches: [GitBranchInfo]
    let stashes: [GitStashEntry]
    let submodules: [GitSubmoduleInfo]
    let mergeConflicts: [GitChangeEntry]
    let stagedChanges: [GitChangeEntry]
    let unstagedChanges: [GitChangeEntry]

    var totalChangeCount: Int {
        mergeConflicts.count + stagedChanges.count + unstagedChanges.count
    }

    var hasChanges: Bool {
        totalChangeCount > 0
    }
}

struct GitGraphRef: Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Equatable, Hashable, Sendable {
        case head
        case localBranch
        case remoteBranch
        case tag
        case stash
    }

    let kind: Kind
    let name: String
    let isCurrentBranch: Bool

    var id: String {
        "\(kind.rawValue):\(name)"
    }
}

struct GitGraphCommit: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let shortHash: String
    let parents: [String]
    let authorName: String
    let authorEmail: String
    let committerName: String
    let committerEmail: String
    let authorDate: Date
    let relativeDate: String
    let formattedDate: String
    let fullDate: String
    let subject: String
    let body: String
    let refs: [GitGraphRef]

    var isMerge: Bool {
        parents.count > 1
    }

    var isHead: Bool {
        refs.contains { $0.kind == .head || $0.isCurrentBranch }
    }
}

struct GitCommitFileChange: Identifiable, Equatable, Hashable, Sendable {
    let path: String
    let oldPath: String?
    let status: GitPorcelainCode
    let additions: Int?
    let deletions: Int?

    var id: String { path }

    var displayFileName: String {
        (path as NSString).lastPathComponent
    }

    var displayDirectory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }
}

struct GitCommitDetail: Equatable, Sendable {
    let commit: GitGraphCommit
    let files: [GitCommitFileChange]
}

struct GitDiffLine: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case meta
        case hunkHeader
        case context
        case addition
        case deletion
    }

    let id: Int
    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
}

struct GitFileDiff: Equatable, Sendable {
    let title: String
    let filePath: String
    let subtitle: String?
    let lines: [GitDiffLine]
    let additions: Int
    let deletions: Int
    let isBinary: Bool
    let isTruncated: Bool
    let isEmpty: Bool

    static func parse(
        title: String,
        filePath: String,
        subtitle: String? = nil,
        rawDiff: String,
        maxLines: Int = 4000
    ) -> GitFileDiff {
        if rawDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return GitFileDiff(
                title: title,
                filePath: filePath,
                subtitle: subtitle,
                lines: [],
                additions: 0,
                deletions: 0,
                isBinary: false,
                isTruncated: false,
                isEmpty: true
            )
        }

        let rawLines = rawDiff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var parsed: [GitDiffLine] = []
        parsed.reserveCapacity(min(rawLines.count, maxLines))

        var oldLine = 0
        var newLine = 0
        var additions = 0
        var deletions = 0
        var isBinary = false
        var isTruncated = false

        for (index, line) in rawLines.enumerated() {
            if parsed.count >= maxLines {
                isTruncated = true
                break
            }
            if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                isBinary = true
            }

            if line.hasPrefix("@@") {
                if let range = parseHunkHeader(line) {
                    oldLine = range.oldStart
                    newLine = range.newStart
                }
                parsed.append(GitDiffLine(
                    id: index,
                    kind: .hunkHeader,
                    oldLineNumber: nil,
                    newLineNumber: nil,
                    text: line
                ))
            } else if line.hasPrefix("diff --git")
                || line.hasPrefix("index ")
                || line.hasPrefix("--- ")
                || line.hasPrefix("+++ ")
                || line.hasPrefix("new file mode")
                || line.hasPrefix("deleted file mode")
                || line.hasPrefix("rename from")
                || line.hasPrefix("rename to")
                || line.hasPrefix("similarity index") {
                parsed.append(GitDiffLine(
                    id: index,
                    kind: .meta,
                    oldLineNumber: nil,
                    newLineNumber: nil,
                    text: line
                ))
            } else if line.hasPrefix("+") {
                additions += 1
                parsed.append(GitDiffLine(
                    id: index,
                    kind: .addition,
                    oldLineNumber: nil,
                    newLineNumber: newLine > 0 ? newLine : nil,
                    text: line
                ))
                if newLine > 0 { newLine += 1 }
            } else if line.hasPrefix("-") {
                deletions += 1
                parsed.append(GitDiffLine(
                    id: index,
                    kind: .deletion,
                    oldLineNumber: oldLine > 0 ? oldLine : nil,
                    newLineNumber: nil,
                    text: line
                ))
                if oldLine > 0 { oldLine += 1 }
            } else {
                let isNoNewlineMarker = line.hasPrefix("\\ No newline")
                parsed.append(GitDiffLine(
                    id: index,
                    kind: isNoNewlineMarker ? .meta : .context,
                    oldLineNumber: isNoNewlineMarker ? nil : (oldLine > 0 ? oldLine : nil),
                    newLineNumber: isNoNewlineMarker ? nil : (newLine > 0 ? newLine : nil),
                    text: line
                ))
                if !isNoNewlineMarker {
                    if oldLine > 0 { oldLine += 1 }
                    if newLine > 0 { newLine += 1 }
                }
            }
        }

        return GitFileDiff(
            title: title,
            filePath: filePath,
            subtitle: subtitle,
            lines: parsed,
            additions: additions,
            deletions: deletions,
            isBinary: isBinary,
            isTruncated: isTruncated,
            isEmpty: parsed.isEmpty
        )
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, newStart: Int)? {
        // Format: @@ -12,7 +14,9 @@ optional context
        guard let minusRange = line.range(of: "-"),
              let plusRange = line.range(of: "+", range: minusRange.upperBound..<line.endIndex) else {
            return nil
        }
        let oldPart = line[minusRange.upperBound..<plusRange.lowerBound]
            .trimmingCharacters(in: .whitespaces)
            .split(separator: ",")
            .first
            .flatMap { Int($0) }
        let newSlice = line[plusRange.upperBound...]
        let newPart = newSlice
            .split(separator: " ")
            .first?
            .split(separator: ",")
            .first
            .flatMap { Int($0) }
        guard let oldStart = oldPart, let newStart = newPart else { return nil }
        return (oldStart, newStart)
    }
}
