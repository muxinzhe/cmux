import AppKit
import CmuxFoundation
import SwiftUI

// MARK: - Diff Display Model & Transformations

private enum GitDiffDisplayItem: Equatable {
    case meta(GitDiffLine)
    case hunkHeader(GitDiffLine)
    case unchangedPlaceholder(id: Int, count: Int)
    case inlineLine(
        line: GitDiffLine,
        effectiveKind: GitDiffLine.Kind,
        highlightRange: NSRange?
    )
    case sideBySideRow(
        left: SideCell?,
        right: SideCell?
    )

    struct SideCell: Equatable {
        let lineNumber: Int?
        let text: String
        let kind: GitDiffLine.Kind
        let highlightRange: NSRange?
    }
}

private struct GitDiffRenderModel: Equatable {
    let items: [GitDiffDisplayItem]
    let additions: Int
    let deletions: Int
}

private enum GitDiffModelBuilder {
    private struct NormalizedLine {
        let original: GitDiffLine
        let effectiveKind: GitDiffLine.Kind
        /// Line body without leading `+`/`-`/` ` marker.
        let body: String
    }

    static func build(
        from diff: GitFileDiff,
        showTrimWhitespaceDiff: Bool,
        collapseUnchangedRegions: Bool,
        expandedRegionIDs: Set<Int>,
        sideBySide: Bool
    ) -> GitDiffRenderModel {
        // 1. Normalize lines and optionally ignore leading/trailing whitespace-only changes.
        let normalized = normalizeLines(
            diff.lines,
            ignoreTrimWhitespace: !showTrimWhitespaceDiff
        )

        var additions = 0
        var deletions = 0
        for item in normalized {
            if item.effectiveKind == .addition { additions += 1 }
            else if item.effectiveKind == .deletion { deletions += 1 }
        }

        // 2. Build display items (inline or side-by-side) with optional unchanged region collapsing.
        var items: [GitDiffDisplayItem] = []
        var regionCounter = 0

        var i = 0
        while i < normalized.count {
            let entry = normalized[i]
            switch entry.effectiveKind {
            case .meta:
                items.append(.meta(entry.original))
                i += 1

            case .hunkHeader:
                items.append(.hunkHeader(entry.original))
                i += 1

            case .context:
                // Gather contiguous run of context lines
                var j = i
                while j < normalized.count && normalized[j].effectiveKind == .context {
                    j += 1
                }
                let run = Array(normalized[i..<j])
                appendContextRun(
                    run,
                    collapseUnchangedRegions: collapseUnchangedRegions,
                    expandedRegionIDs: expandedRegionIDs,
                    sideBySide: sideBySide,
                    regionCounter: &regionCounter,
                    into: &items
                )
                i = j

            case .deletion, .addition:
                // Gather contiguous change block (deletions then additions) for pairing & intraline highlights
                var j = i
                while j < normalized.count &&
                        (normalized[j].effectiveKind == .deletion || normalized[j].effectiveKind == .addition) {
                    j += 1
                }
                let block = Array(normalized[i..<j])
                appendChangeBlock(block, sideBySide: sideBySide, into: &items)
                i = j
            }
        }

        return GitDiffRenderModel(items: items, additions: additions, deletions: deletions)
    }

    private static func normalizeLines(
        _ lines: [GitDiffLine],
        ignoreTrimWhitespace: Bool
    ) -> [NormalizedLine] {
        var result: [NormalizedLine] = lines.map { line in
            let body: String
            switch line.kind {
            case .addition, .deletion, .context:
                if line.text.first == "+" || line.text.first == "-" || line.text.first == " " {
                    body = String(line.text.dropFirst())
                } else {
                    body = line.text
                }
            case .meta, .hunkHeader:
                body = line.text
            }
            return NormalizedLine(original: line, effectiveKind: line.kind, body: body)
        }

        guard ignoreTrimWhitespace else { return result }

        // Within each contiguous deletion+addition block, pair lines whose trimmed
        // leading/trailing whitespace content is identical and downgrade them to `.context`.
        var idx = 0
        while idx < result.count {
            guard result[idx].effectiveKind == .deletion || result[idx].effectiveKind == .addition else {
                idx += 1
                continue
            }
            var end = idx
            while end < result.count &&
                    (result[end].effectiveKind == .deletion || result[end].effectiveKind == .addition) {
                end += 1
            }

            let delIndices = (idx..<end).filter { result[$0].effectiveKind == .deletion }
            let addIndices = (idx..<end).filter { result[$0].effectiveKind == .addition }

            var dropDeletion = Set<Int>()
            var downgradedAddition = Set<Int>()
            var addCursor = 0
            for dIdx in delIndices {
                let dTrimmed = trimLeadingTrailingWhitespace(result[dIdx].body)
                var matchedAdd: Int?
                for k in addCursor..<addIndices.count {
                    let aIdx = addIndices[k]
                    if trimLeadingTrailingWhitespace(result[aIdx].body) == dTrimmed {
                        matchedAdd = k
                        break
                    }
                }
                if let matched = matchedAdd {
                    dropDeletion.insert(dIdx)
                    downgradedAddition.insert(addIndices[matched])
                    addCursor = matched + 1
                }
            }

            if !dropDeletion.isEmpty {
                var rebuilt: [NormalizedLine] = []
                for k in idx..<end {
                    if dropDeletion.contains(k) { continue }
                    if downgradedAddition.contains(k) {
                        let orig = result[k].original
                        let ctxLine = GitDiffLine(
                            id: orig.id,
                            kind: .context,
                            oldLineNumber: orig.oldLineNumber ?? orig.newLineNumber,
                            newLineNumber: orig.newLineNumber,
                            text: " " + result[k].body
                        )
                        rebuilt.append(NormalizedLine(original: ctxLine, effectiveKind: .context, body: result[k].body))
                    } else {
                        rebuilt.append(result[k])
                    }
                }
                result.replaceSubrange(idx..<end, with: rebuilt)
                idx += rebuilt.count
            } else {
                idx = end
            }
        }

        return result
    }

    private static func trimLeadingTrailingWhitespace(_ text: String) -> Substring {
        var start = text.startIndex
        var end = text.endIndex
        while start < end && (text[start] == " " || text[start] == "\t") {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return text[start..<end]
    }

    private static func appendContextRun(
        _ run: [NormalizedLine],
        collapseUnchangedRegions: Bool,
        expandedRegionIDs: Set<Int>,
        sideBySide: Bool,
        regionCounter: inout Int,
        into items: inout [GitDiffDisplayItem]
    ) {
        let keepEdgeLines = 1
        let minCollapsibleCount = 3

        if collapseUnchangedRegions,
           run.count >= keepEdgeLines * 2 + minCollapsibleCount {
            let regionID = regionCounter
            regionCounter += 1

            if !expandedRegionIDs.contains(regionID) {
                for entry in run.prefix(keepEdgeLines) {
                    appendSingleContext(entry, sideBySide: sideBySide, into: &items)
                }
                let hiddenCount = run.count - keepEdgeLines * 2
                items.append(.unchangedPlaceholder(id: regionID, count: hiddenCount))
                for entry in run.suffix(keepEdgeLines) {
                    appendSingleContext(entry, sideBySide: sideBySide, into: &items)
                }
                return
            }
        }

        for entry in run {
            appendSingleContext(entry, sideBySide: sideBySide, into: &items)
        }
    }

    private static func appendSingleContext(
        _ entry: NormalizedLine,
        sideBySide: Bool,
        into items: inout [GitDiffDisplayItem]
    ) {
        if sideBySide {
            let left = GitDiffDisplayItem.SideCell(
                lineNumber: entry.original.oldLineNumber,
                text: entry.body,
                kind: .context,
                highlightRange: nil
            )
            let right = GitDiffDisplayItem.SideCell(
                lineNumber: entry.original.newLineNumber,
                text: entry.body,
                kind: .context,
                highlightRange: nil
            )
            items.append(.sideBySideRow(left: left, right: right))
        } else {
            items.append(.inlineLine(line: entry.original, effectiveKind: .context, highlightRange: nil))
        }
    }

    private static func appendChangeBlock(
        _ block: [NormalizedLine],
        sideBySide: Bool,
        into items: inout [GitDiffDisplayItem]
    ) {
        let deletions = block.filter { $0.effectiveKind == .deletion }
        let additions = block.filter { $0.effectiveKind == .addition }
        let pairedCount = min(deletions.count, additions.count)

        var delHighlights: [NSRange?] = Array(repeating: nil, count: deletions.count)
        var addHighlights: [NSRange?] = Array(repeating: nil, count: additions.count)
        for p in 0..<pairedCount {
            let (dRange, aRange) = intralineDiffRanges(old: deletions[p].body, new: additions[p].body)
            delHighlights[p] = dRange
            addHighlights[p] = aRange
        }

        if sideBySide {
            let maxCount = max(deletions.count, additions.count)
            for row in 0..<maxCount {
                let left: GitDiffDisplayItem.SideCell? = row < deletions.count
                    ? GitDiffDisplayItem.SideCell(
                        lineNumber: deletions[row].original.oldLineNumber,
                        text: deletions[row].body,
                        kind: .deletion,
                        highlightRange: delHighlights[row]
                    )
                    : nil
                let right: GitDiffDisplayItem.SideCell? = row < additions.count
                    ? GitDiffDisplayItem.SideCell(
                        lineNumber: additions[row].original.newLineNumber,
                        text: additions[row].body,
                        kind: .addition,
                        highlightRange: addHighlights[row]
                    )
                    : nil
                items.append(.sideBySideRow(left: left, right: right))
            }
        } else {
            for (idx, del) in deletions.enumerated() {
                items.append(.inlineLine(
                    line: del.original,
                    effectiveKind: .deletion,
                    highlightRange: delHighlights[idx]
                ))
            }
            for (idx, add) in additions.enumerated() {
                items.append(.inlineLine(
                    line: add.original,
                    effectiveKind: .addition,
                    highlightRange: addHighlights[idx]
                ))
            }
        }
    }

    /// Computes the changed UTF-16 subrange in `old` and `new` by trimming common prefix and suffix.
    private static func intralineDiffRanges(old: String, new: String) -> (NSRange?, NSRange?) {
        let oldChars = Array(old.utf16)
        let newChars = Array(new.utf16)
        guard !oldChars.isEmpty || !newChars.isEmpty else { return (nil, nil) }

        var prefix = 0
        let minLen = min(oldChars.count, newChars.count)
        while prefix < minLen && oldChars[prefix] == newChars[prefix] {
            prefix += 1
        }

        var suffix = 0
        while suffix < (minLen - prefix) &&
                oldChars[oldChars.count - 1 - suffix] == newChars[newChars.count - 1 - suffix] {
            suffix += 1
        }

        let oldLen = oldChars.count - prefix - suffix
        let newLen = newChars.count - prefix - suffix
        let oldRange = oldLen > 0 ? NSRange(location: prefix, length: oldLen) : nil
        let newRange = newLen > 0 ? NSRange(location: prefix, length: newLen) : nil
        return (oldRange, newRange)
    }
}

// MARK: - Main Diff View

@MainActor
final class GitDiffScrollState {
    var inlineOrigin: NSPoint?
    var sideBySideY: CGFloat?
}

struct GitDiffView: View {
    let diff: GitFileDiff?
    let isLoading: Bool
    var scrollState: GitDiffScrollState?
    var onOpenFile: (() -> Void)?
    var onClose: (() -> Void)?

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @AppStorage("cmux.gitDiff.showTrimWhitespaceDiff") private var showTrimWhitespaceDiff: Bool = true
    @AppStorage("cmux.gitDiff.collapseUnchangedRegions") private var collapseUnchangedRegions: Bool = false
    @AppStorage("cmux.gitDiff.sideBySide") private var sideBySide: Bool = true
    @State private var expandedRegionIDs: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            if let diff {
                let model = GitDiffModelBuilder.build(
                    from: diff,
                    showTrimWhitespaceDiff: showTrimWhitespaceDiff,
                    collapseUnchangedRegions: collapseUnchangedRegions,
                    expandedRegionIDs: expandedRegionIDs,
                    sideBySide: sideBySide
                )
                headerBar(diff: diff, model: model)
                Divider()
                contentBody(diff: diff, model: model)
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading diff…")
                        .cmuxFont(size: 11)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Select a file to view changes")
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: diff?.filePath) { _, _ in
            expandedRegionIDs.removeAll()
        }
        .onChange(of: collapseUnchangedRegions) { _, _ in
            expandedRegionIDs.removeAll()
        }
    }

    private func headerBar(diff: GitFileDiff, model: GitDiffRenderModel) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.text")
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(diff.filePath)
                    .cmuxFont(size: 11, weight: .medium, design: .monospaced)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle = diff.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .cmuxFont(size: 10)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)

            if model.additions > 0 || model.deletions > 0 {
                HStack(spacing: 4) {
                    if model.additions > 0 {
                        Text("+\(model.additions)")
                            .cmuxFont(size: 10, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Color(red: 0.35, green: 0.78, blue: 0.45))
                    }
                    if model.deletions > 0 {
                        Text("-\(model.deletions)")
                            .cmuxFont(size: 10, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Color(red: 0.94, green: 0.38, blue: 0.38))
                    }
                }
                .padding(.trailing, 4)
            }

            // 1. Show Leading/Trailing Whitespace Diff
            diffToggleIconButton(
                systemName: "space",
                isActive: showTrimWhitespaceDiff,
                help: showTrimWhitespaceDiff
                    ? "Show Leading/Trailing Whitespace Diff (On) — Click to Ignore Trim Whitespace"
                    : "Ignore Leading/Trailing Whitespace (On) — Click to Show Whitespace Diff"
            ) {
                showTrimWhitespaceDiff.toggle()
            }

            // 2. Toggle Collapse Unchanged Regions
            diffToggleIconButton(
                systemName: collapseUnchangedRegions ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                isActive: collapseUnchangedRegions,
                help: collapseUnchangedRegions
                    ? "Expand Unchanged Regions"
                    : "Collapse Unchanged Regions"
            ) {
                collapseUnchangedRegions.toggle()
            }

            // 3. Toggle Side-by-Side / Inline Diff
            diffToggleIconButton(
                systemName: sideBySide ? "rectangle.split.2x1" : "rectangle.split.1x2",
                isActive: sideBySide,
                help: sideBySide
                    ? "Side-by-Side View (Click to Switch to Inline View)"
                    : "Inline View (Click to Switch to Side-by-Side View)"
            ) {
                sideBySide.toggle()
            }

            if onOpenFile != nil || onClose != nil {
                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 2)
            }

            if let onOpenFile {
                Button(action: onOpenFile) {
                    Image(systemName: "arrow.up.right.square")
                        .cmuxFont(size: 11)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Open File")
            }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .cmuxFont(size: 10, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Close Diff")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03))
    }

    private func diffToggleIconButton(
        systemName: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .cmuxFont(size: 11, weight: isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? Color.accentColor : .secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(VSCodeIconButtonStyle(cornerRadius: 4, isActive: isActive))
        .help(help)
    }

    @ViewBuilder
    private func contentBody(diff: GitFileDiff, model: GitDiffRenderModel) -> some View {
        if isLoading {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading diff…")
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if diff.isBinary {
            VStack(spacing: 6) {
                Image(systemName: "doc.zipper")
                    .cmuxFont(size: 20)
                    .foregroundStyle(.secondary)
                Text("Binary file not shown")
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if diff.isEmpty {
            Text("No textual diff available")
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if sideBySide {
            GitSideBySideDiffView(
                model: model,
                isTruncated: diff.isTruncated,
                showWhitespaceMarkers: showTrimWhitespaceDiff,
                scrollState: scrollState,
                onExpandRegion: { id in expandedRegionIDs.insert(id) }
            )
        } else {
            GitInlineDiffView(
                model: model,
                isTruncated: diff.isTruncated,
                showWhitespaceMarkers: showTrimWhitespaceDiff,
                scrollState: scrollState,
                onExpandRegion: { id in expandedRegionIDs.insert(id) }
            )
        }
    }
}

// MARK: - Diff Layout Metrics

private struct GitDiffLayoutMetrics {
    let codeRowHeight: CGFloat
    let hunkRowHeight: CGFloat
    let bannerRowHeight: CGFloat
    let truncatedRowHeight: CGFloat
    let inlineWidth: CGFloat
    let leftWidth: CGFloat
    let rightWidth: CGFloat

    static func measure(
        items: [GitDiffDisplayItem],
        font: NSFont,
        isTruncated: Bool
    ) -> GitDiffLayoutMetrics {
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let codeRowHeight = max(16, lineHeight + 2)
        let hunkRowHeight = max(18, lineHeight + 4)
        let bannerRowHeight: CGFloat = 22
        let truncatedRowHeight = max(24, lineHeight + 16)

        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let inlineGutterWidth = ("0000 0000 + " as NSString).size(withAttributes: attrs).width
        let sideGutterWidth = ("0000 + " as NSString).size(withAttributes: attrs).width
        let horizontalPadding: CGFloat = 12
        let trailingBuffer: CGFloat = 24

        var inlineCandidates: [(score: Int, text: String, prefixWidth: CGFloat)] = []
        var leftCandidates: [(score: Int, text: String, prefixWidth: CGFloat)] = []
        var rightCandidates: [(score: Int, text: String, prefixWidth: CGFloat)] = []

        func consider(
            _ text: String,
            prefixWidth: CGFloat,
            into candidates: inout [(score: Int, text: String, prefixWidth: CGFloat)]
        ) {
            let score = estimatedDisplayColumns(text)
            if candidates.count < 4 {
                candidates.append((score, text, prefixWidth))
                candidates.sort { $0.score > $1.score }
            } else if let last = candidates.last, score > last.score {
                candidates[candidates.count - 1] = (score, text, prefixWidth)
                candidates.sort { $0.score > $1.score }
            }
        }

        for item in items {
            switch item {
            case .meta(let line):
                consider(line.text, prefixWidth: inlineGutterWidth, into: &inlineCandidates)
                consider(line.text, prefixWidth: 4, into: &leftCandidates)
            case .hunkHeader(let line):
                consider(line.text, prefixWidth: inlineGutterWidth, into: &inlineCandidates)
                consider(line.text, prefixWidth: 4, into: &leftCandidates)
            case .unchangedPlaceholder:
                break
            case .inlineLine(let line, _, _):
                let body: String
                if line.text.first == "+" || line.text.first == "-" || line.text.first == " " {
                    body = String(line.text.dropFirst())
                } else {
                    body = line.text
                }
                consider(body, prefixWidth: inlineGutterWidth, into: &inlineCandidates)
            case .sideBySideRow(let left, let right):
                if let left {
                    consider(left.text, prefixWidth: sideGutterWidth, into: &leftCandidates)
                }
                if let right {
                    consider(right.text, prefixWidth: sideGutterWidth, into: &rightCandidates)
                }
            }
        }

        if isTruncated {
            let notice = "… diff truncated for performance …"
            consider(notice, prefixWidth: 4, into: &inlineCandidates)
            consider(notice, prefixWidth: 4, into: &leftCandidates)
        }

        func maxMeasuredWidth(_ candidates: [(score: Int, text: String, prefixWidth: CGFloat)]) -> CGFloat {
            var maxWidth: CGFloat = 0
            for candidate in candidates {
                let expanded = candidate.text.contains("\t")
                    ? candidate.text.replacingOccurrences(of: "\t", with: "        ")
                    : candidate.text
                let textWidth = ceil((expanded as NSString).size(withAttributes: attrs).width)
                let total = candidate.prefixWidth + textWidth + horizontalPadding + trailingBuffer
                if total > maxWidth {
                    maxWidth = total
                }
            }
            return maxWidth
        }

        return GitDiffLayoutMetrics(
            codeRowHeight: codeRowHeight,
            hunkRowHeight: hunkRowHeight,
            bannerRowHeight: bannerRowHeight,
            truncatedRowHeight: truncatedRowHeight,
            inlineWidth: maxMeasuredWidth(inlineCandidates),
            leftWidth: maxMeasuredWidth(leftCandidates),
            rightWidth: maxMeasuredWidth(rightCandidates)
        )
    }

    private static func estimatedDisplayColumns(_ text: String) -> Int {
        var columns = 0
        for scalar in text.unicodeScalars {
            if scalar.value == 9 { // tab
                columns += 8
            } else if scalar.value < 128 {
                columns += 1
            } else {
                columns += 2
            }
        }
        return columns
    }
}

// MARK: - Inline Diff Renderer

private struct GitInlineDiffView: View {
    let model: GitDiffRenderModel
    let isTruncated: Bool
    let showWhitespaceMarkers: Bool
    let scrollState: GitDiffScrollState?
    let onExpandRegion: (Int) -> Void

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @StateObject private var scrollCoordinator = GitInlineScrollPersistenceCoordinator()

    var body: some View {
        let nsFont = CmuxCodeFontResolver.terminalFont(weight: .regular)
        let font = Font(nsFont)
        let metrics = GitDiffLayoutMetrics.measure(
            items: model.items,
            font: nsFont,
            isTruncated: isTruncated
        )

        GeometryReader { proxy in
            let contentWidth = max(proxy.size.width, metrics.inlineWidth)
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.items.enumerated()), id: \.offset) { _, item in
                        switch item {
                        case .meta(let line):
                            Text("          \(line.text)")
                                .font(font)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .frame(width: contentWidth, height: metrics.codeRowHeight, alignment: .leading)
                        case .hunkHeader(let line):
                            Text("          \(line.text)")
                                .font(font)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(GitDiffPalette.hunkFg)
                                .padding(.horizontal, 6)
                                .frame(width: contentWidth, height: metrics.hunkRowHeight, alignment: .leading)
                                .background(GitDiffPalette.hunkBg)
                        case .unchangedPlaceholder(let id, let count):
                            GitDiffCollapsedRegionBanner(count: count) {
                                onExpandRegion(id)
                            }
                            .frame(width: contentWidth, height: metrics.bannerRowHeight, alignment: .leading)
                        case .inlineLine(let line, let effectiveKind, let highlightRange):
                            inlineRow(
                                line: line,
                                effectiveKind: effectiveKind,
                                highlightRange: highlightRange,
                                font: font,
                                contentWidth: contentWidth,
                                rowHeight: metrics.codeRowHeight
                            )
                        case .sideBySideRow:
                            EmptyView()
                        }
                    }
                    if isTruncated {
                        Text("… diff truncated for performance …")
                            .font(font)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .frame(width: contentWidth, height: metrics.truncatedRowHeight, alignment: .leading)
                    }
                }
                .frame(width: contentWidth, alignment: .leading)
                .textSelection(.enabled)
                .background(
                    GitInlineScrollViewProbe(
                        coordinator: scrollCoordinator,
                        scrollState: scrollState
                    )
                    .frame(width: 0, height: 0)
                )
            }
        }
    }

    private func inlineRow(
        line: GitDiffLine,
        effectiveKind: GitDiffLine.Kind,
        highlightRange: NSRange?,
        font: Font,
        contentWidth: CGFloat,
        rowHeight: CGFloat
    ) -> some View {
        let oldStr = line.oldLineNumber.map { String(format: "%4d", $0) } ?? "    "
        let newStr = line.newLineNumber.map { String(format: "%4d", $0) } ?? "    "
        let marker: String
        let body: String
        if line.text.first == "+" || line.text.first == "-" || line.text.first == " " {
            marker = effectiveKind == .context ? " " : String(line.text.prefix(1))
            body = String(line.text.dropFirst())
        } else {
            marker = effectiveKind == .addition ? "+" : (effectiveKind == .deletion ? "-" : " ")
            body = line.text
        }

        return HStack(spacing: 0) {
            Text("\(oldStr) \(newStr) \(marker) ")
                .font(font)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(GitDiffPalette.gutterColor)
            Text(GitDiffLineHighlighter.attributedText(
                body: body,
                kind: effectiveKind,
                highlightRange: highlightRange,
                showWhitespaceMarkers: showWhitespaceMarkers
            ))
            .font(font)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(width: contentWidth, height: rowHeight, alignment: .leading)
        .background(GitDiffPalette.lineBackground(for: effectiveKind))
    }
}

@MainActor
private final class GitInlineScrollPersistenceCoordinator: NSObject, ObservableObject {
    private weak var scrollView: NSScrollView?
    private weak var scrollState: GitDiffScrollState?
    private var pendingRestoredOrigin: NSPoint?
    private var isRestoring = false

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func register(scrollView: NSScrollView, scrollState: GitDiffScrollState?) {
        self.scrollState = scrollState
        guard self.scrollView !== scrollView else { return }
        if let oldClip = self.scrollView?.contentView {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: oldClip)
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: oldClip)
        }
        self.scrollView = scrollView
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleFrameChanged(_:)),
            name: NSView.frameDidChangeNotification,
            object: clipView
        )
        if let saved = scrollState?.inlineOrigin, saved.y > 0.5 || saved.x > 0.5 {
            pendingRestoredOrigin = saved
            applyPendingRestoreIfReady()
            if pendingRestoredOrigin != nil {
                DispatchQueue.main.async { [weak self] in
                    self?.applyPendingRestoreIfReady()
                }
            }
        }
    }

    @objc private func handleFrameChanged(_ notification: Notification) {
        applyPendingRestoreIfReady()
    }

    @objc private func handleBoundsChanged(_ notification: Notification) {
        guard !isRestoring,
              pendingRestoredOrigin == nil,
              let scrollView,
              let docHeight = scrollView.documentView?.frame.height,
              scrollView.contentView.bounds.height > 1,
              docHeight > 1 else { return }
        scrollState?.inlineOrigin = scrollView.contentView.bounds.origin
    }

    private func applyPendingRestoreIfReady() {
        guard let target = pendingRestoredOrigin,
              let scrollView,
              let docView = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        guard clipView.bounds.height > 1, docView.frame.height > clipView.bounds.height + 0.5 else { return }
        isRestoring = true
        let constrained = clipView.constrainBoundsRect(NSRect(origin: target, size: clipView.bounds.size))
        clipView.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(clipView)
        isRestoring = false
        pendingRestoredOrigin = nil
        scrollState?.inlineOrigin = constrained.origin
    }
}

private struct GitInlineScrollViewProbe: NSViewRepresentable {
    let coordinator: GitInlineScrollPersistenceCoordinator
    let scrollState: GitDiffScrollState?

    func makeNSView(context: Context) -> GitSideBySideScrollViewProbe.ProbeView {
        let view = GitSideBySideScrollViewProbe.ProbeView()
        view.onAttach = { [weak coordinator, weak scrollState] scrollView in
            coordinator?.register(scrollView: scrollView, scrollState: scrollState)
        }
        return view
    }

    func updateNSView(_ nsView: GitSideBySideScrollViewProbe.ProbeView, context: Context) {
        nsView.onAttach = { [weak coordinator, weak scrollState] scrollView in
            coordinator?.register(scrollView: scrollView, scrollState: scrollState)
        }
        nsView.attachIfPossible()
    }
}

// MARK: - Side-by-Side Diff Renderer

@MainActor
private final class GitSideBySideScrollSyncCoordinator: NSObject, ObservableObject {
    private weak var leftScrollView: NSScrollView?
    private weak var rightScrollView: NSScrollView?
    private weak var scrollState: GitDiffScrollState?
    private var pendingRestoredY: CGFloat?
    private var hasArmedRestore = false
    private var isSyncing = false

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func register(scrollView: NSScrollView, isLeft: Bool, scrollState: GitDiffScrollState?) {
        self.scrollState = scrollState
        if !hasArmedRestore, let savedY = scrollState?.sideBySideY, savedY > 0.5 {
            hasArmedRestore = true
            pendingRestoredY = savedY
        }
        if isLeft {
            guard leftScrollView !== scrollView else {
                applyPendingRestoreIfReady()
                return
            }
            if let oldClip = leftScrollView?.contentView {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSView.boundsDidChangeNotification,
                    object: oldClip
                )
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSView.frameDidChangeNotification,
                    object: oldClip
                )
            }
            leftScrollView = scrollView
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollView.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleLeftBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: scrollView.contentView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleViewportFrameChanged(_:)),
                name: NSView.frameDidChangeNotification,
                object: scrollView.contentView
            )
        } else {
            guard rightScrollView !== scrollView else {
                applyPendingRestoreIfReady()
                return
            }
            if let oldClip = rightScrollView?.contentView {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSView.boundsDidChangeNotification,
                    object: oldClip
                )
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSView.frameDidChangeNotification,
                    object: oldClip
                )
            }
            rightScrollView = scrollView
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollView.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleRightBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: scrollView.contentView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleViewportFrameChanged(_:)),
                name: NSView.frameDidChangeNotification,
                object: scrollView.contentView
            )
        }
        applyPendingRestoreIfReady()
        if pendingRestoredY != nil {
            DispatchQueue.main.async { [weak self] in
                self?.applyPendingRestoreIfReady()
            }
        }
    }

    @objc private func handleViewportFrameChanged(_ notification: Notification) {
        applyPendingRestoreIfReady()
    }

    private func applyPendingRestoreIfReady() {
        guard let targetY = pendingRestoredY,
              let left = leftScrollView,
              let right = rightScrollView,
              let leftDoc = left.documentView,
              let rightDoc = right.documentView else { return }
        let leftClip = left.contentView
        let rightClip = right.contentView
        guard leftClip.bounds.height > 1,
              rightClip.bounds.height > 1,
              leftDoc.frame.height > leftClip.bounds.height + 0.5,
              rightDoc.frame.height > rightClip.bounds.height + 0.5 else { return }

        isSyncing = true
        for sv in [left, right] {
            let clip = sv.contentView
            let target = NSPoint(x: clip.bounds.origin.x, y: targetY)
            let constrained = clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size))
            clip.scroll(to: constrained.origin)
            sv.reflectScrolledClipView(clip)
        }
        isSyncing = false
        pendingRestoredY = nil
        scrollState?.sideBySideY = left.contentView.bounds.origin.y
    }

    @objc private func handleLeftBoundsChanged(_ notification: Notification) {
        syncVerticalOffset(fromLeft: true)
    }

    @objc private func handleRightBoundsChanged(_ notification: Notification) {
        syncVerticalOffset(fromLeft: false)
    }

    private func syncVerticalOffset(fromLeft: Bool) {
        guard !isSyncing, pendingRestoredY == nil else { return }
        guard let source = fromLeft ? leftScrollView : rightScrollView,
              let target = fromLeft ? rightScrollView : leftScrollView else { return }

        let sourceY = source.contentView.bounds.origin.y
        if source.contentView.bounds.height > 1,
           (source.documentView?.frame.height ?? 0) > 1 {
            scrollState?.sideBySideY = sourceY
        }
        let targetOrigin = target.contentView.bounds.origin
        let maxTargetY: CGFloat
        if let docView = target.documentView {
            maxTargetY = max(0, docView.frame.height - target.contentView.bounds.height)
        } else {
            maxTargetY = sourceY
        }
        let clampedY = min(max(0, sourceY), maxTargetY)
        guard abs(targetOrigin.y - clampedY) > 0.5 else { return }

        isSyncing = true
        target.contentView.scroll(to: NSPoint(x: targetOrigin.x, y: clampedY))
        target.reflectScrolledClipView(target.contentView)
        isSyncing = false
    }
}

private struct GitSideBySideScrollViewProbe: NSViewRepresentable {
    let coordinator: GitSideBySideScrollSyncCoordinator
    let isLeft: Bool
    let scrollState: GitDiffScrollState?

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onAttach = { [weak coordinator, weak scrollState] scrollView in
            coordinator?.register(scrollView: scrollView, isLeft: isLeft, scrollState: scrollState)
        }
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onAttach = { [weak coordinator, weak scrollState] scrollView in
            coordinator?.register(scrollView: scrollView, isLeft: isLeft, scrollState: scrollState)
        }
        nsView.attachIfPossible()
    }

    final class ProbeView: NSView {
        var onAttach: ((NSScrollView) -> Void)?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfPossible()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfPossible()
        }

        func attachIfPossible() {
            guard let scrollView = enclosingScrollView else { return }
            onAttach?(scrollView)
        }
    }
}

private struct GitSideBySideDiffView: View {
    let model: GitDiffRenderModel
    let isTruncated: Bool
    let showWhitespaceMarkers: Bool
    let scrollState: GitDiffScrollState?
    let onExpandRegion: (Int) -> Void

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @StateObject private var scrollCoordinator = GitSideBySideScrollSyncCoordinator()
    @State private var hoveredRegionID: Int?

    var body: some View {
        let nsFont = CmuxCodeFontResolver.terminalFont(weight: .regular)
        let font = Font(nsFont)
        let metrics = GitDiffLayoutMetrics.measure(
            items: model.items,
            font: nsFont,
            isTruncated: isTruncated
        )

        GeometryReader { proxy in
            let dividerWidth: CGFloat = 1
            let leftViewportWidth = max(0, floor((proxy.size.width - dividerWidth) / 2))
            let rightViewportWidth = max(0, proxy.size.width - dividerWidth - leftViewportWidth)
            let leftContentWidth = max(leftViewportWidth, metrics.leftWidth)
            let rightContentWidth = max(rightViewportWidth, metrics.rightWidth)

            HStack(spacing: 0) {
                sidePane(
                    isLeft: true,
                    font: font,
                    metrics: metrics,
                    contentWidth: leftContentWidth
                )
                .scrollIndicators(.hidden, axes: .vertical)
                .frame(width: leftViewportWidth, height: proxy.size.height)

                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: dividerWidth, height: proxy.size.height)

                sidePane(
                    isLeft: false,
                    font: font,
                    metrics: metrics,
                    contentWidth: rightContentWidth
                )
                .frame(width: rightViewportWidth, height: proxy.size.height)
            }
        }
    }

    private func sidePane(
        isLeft: Bool,
        font: Font,
        metrics: GitDiffLayoutMetrics,
        contentWidth: CGFloat
    ) -> some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.items.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .meta(let line):
                        Text(isLeft ? line.text : " ")
                            .font(font)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .frame(width: contentWidth, height: metrics.codeRowHeight, alignment: .leading)
                    case .hunkHeader(let line):
                        Text(isLeft ? line.text : " ")
                            .font(font)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(GitDiffPalette.hunkFg)
                            .padding(.horizontal, 8)
                            .frame(width: contentWidth, height: metrics.hunkRowHeight, alignment: .leading)
                            .background(GitDiffPalette.hunkBg)
                    case .unchangedPlaceholder(let id, let count):
                        GitDiffCollapsedRegionBanner(
                            count: count,
                            showLabel: isLeft,
                            externalHover: hoveredRegionID == id,
                            onHoverChanged: { hovering in
                                if hovering {
                                    hoveredRegionID = id
                                } else if hoveredRegionID == id {
                                    hoveredRegionID = nil
                                }
                            }
                        ) {
                            onExpandRegion(id)
                        }
                        .frame(width: contentWidth, height: metrics.bannerRowHeight, alignment: .leading)
                    case .sideBySideRow(let left, let right):
                        sideCellView(
                            isLeft ? left : right,
                            font: font,
                            contentWidth: contentWidth,
                            rowHeight: metrics.codeRowHeight
                        )
                    case .inlineLine:
                        EmptyView()
                    }
                }
                if isTruncated {
                    Text(isLeft ? "… diff truncated for performance …" : " ")
                        .font(font)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(width: contentWidth, height: metrics.truncatedRowHeight, alignment: .leading)
                }
            }
            .frame(width: contentWidth, alignment: .leading)
            .textSelection(.enabled)
            .background(
                GitSideBySideScrollViewProbe(
                    coordinator: scrollCoordinator,
                    isLeft: isLeft,
                    scrollState: scrollState
                )
                .frame(width: 0, height: 0)
            )
        }
    }

    @ViewBuilder
    private func sideCellView(
        _ cell: GitDiffDisplayItem.SideCell?,
        font: Font,
        contentWidth: CGFloat,
        rowHeight: CGFloat
    ) -> some View {
        if let cell {
            let lineStr = cell.lineNumber.map { String(format: "%4d", $0) } ?? "    "
            let prefix = cell.kind == .deletion ? "-" : (cell.kind == .addition ? "+" : " ")
            HStack(spacing: 0) {
                Text("\(lineStr) \(prefix) ")
                    .font(font)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(GitDiffPalette.gutterColor)
                Text(GitDiffLineHighlighter.attributedText(
                    body: cell.text,
                    kind: cell.kind,
                    highlightRange: cell.highlightRange,
                    showWhitespaceMarkers: showWhitespaceMarkers
                ))
                .font(font)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(width: contentWidth, height: rowHeight, alignment: .leading)
            .background(GitDiffPalette.lineBackground(for: cell.kind))
        } else {
            // Empty filler row aligned with the opposite side's insertion/deletion
            HStack(spacing: 0) {
                Text(" ")
                    .font(font)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(width: contentWidth, height: rowHeight, alignment: .leading)
            .background(Color.primary.opacity(0.035))
        }
    }
}

// MARK: - Collapsed Unchanged Region Banner

private struct GitDiffCollapsedRegionBanner: View {
    let count: Int
    var showLabel: Bool = true
    var externalHover: Bool? = nil
    var onHoverChanged: ((Bool) -> Void)? = nil
    let onExpand: () -> Void

    @State private var localHovering = false

    private var isHovering: Bool {
        externalHover ?? localHovering
    }

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 6) {
                if showLabel {
                    Image(systemName: "chevron.up.chevron.down")
                        .cmuxFont(size: 9.5, weight: .semibold)
                    Text("\(count) unchanged \(count == 1 ? "line" : "lines")")
                        .cmuxFont(size: 11)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(isHovering ? Color.accentColor : .secondary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(isHovering ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.045))
            .overlay(
                VStack {
                    Divider().opacity(0.4)
                    Spacer()
                    Divider().opacity(0.4)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(VSCodePointingHandHoverModifier { hovering in
            localHovering = hovering
            onHoverChanged?(hovering)
        })
        .help("Click to expand unchanged lines")
    }
}

// MARK: - Diff Palette & Intraline / Whitespace Highlighter

private enum GitDiffPalette {
    static let gutterColor = Color.secondary.opacity(0.55)
    static let hunkFg = Color(red: 0.35, green: 0.65, blue: 0.95)
    static let hunkBg = Color(red: 0.22, green: 0.52, blue: 0.88).opacity(0.14)
    static let addFg = Color(red: 0.25, green: 0.78, blue: 0.42)
    static let addBg = Color(red: 0.18, green: 0.70, blue: 0.34).opacity(0.13)
    static let addIntralineBg = Color(red: 0.18, green: 0.76, blue: 0.36).opacity(0.32)
    static let delFg = Color(red: 0.94, green: 0.38, blue: 0.38)
    static let delBg = Color(red: 0.90, green: 0.26, blue: 0.28).opacity(0.13)
    static let delIntralineBg = Color(red: 0.92, green: 0.26, blue: 0.28).opacity(0.32)

    static func lineBackground(for kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .addition: return addBg
        case .deletion: return delBg
        case .hunkHeader: return hunkBg
        case .context, .meta: return .clear
        }
    }

    static func lineForeground(for kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .addition: return addFg
        case .deletion: return delFg
        case .hunkHeader: return hunkFg
        case .context: return Color.primary.opacity(0.92)
        case .meta: return .secondary
        }
    }
}

private enum GitDiffLineHighlighter {
    static func attributedText(
        body: String,
        kind: GitDiffLine.Kind,
        highlightRange: NSRange?,
        showWhitespaceMarkers: Bool
    ) -> AttributedString {
        // When whitespace diff is shown on changed lines, visualize leading/trailing spaces & tabs
        // with subtle dot/arrow glyphs so whitespace-only changes are immediately visible.
        var display = body
        var leadingWSCount = 0
        var trailingWSCount = 0

        if showWhitespaceMarkers && (kind == .addition || kind == .deletion) && !body.isEmpty {
            let chars = Array(body)
            var s = 0
            while s < chars.count && (chars[s] == " " || chars[s] == "\t") { s += 1 }
            var e = chars.count
            while e > s && (chars[e - 1] == " " || chars[e - 1] == "\t") { e -= 1 }
            leadingWSCount = s
            trailingWSCount = chars.count - e

            if leadingWSCount > 0 || trailingWSCount > 0 {
                var out = ""
                out.reserveCapacity(chars.count)
                for i in 0..<s {
                    out.append(chars[i] == "\t" ? "→" : "·")
                }
                if s < e {
                    out.append(contentsOf: chars[s..<e])
                }
                for i in e..<chars.count {
                    out.append(chars[i] == "\t" ? "→" : "·")
                }
                display = out
            }
        }

        var attr = AttributedString(display)
        attr.foregroundColor = GitDiffPalette.lineForeground(for: kind)

        // Subtle muted tint on leading/trailing whitespace glyphs
        if leadingWSCount > 0 {
            let start = attr.startIndex
            let end = attr.index(start, offsetByCharacters: leadingWSCount)
            if start < end {
                attr[start..<end].foregroundColor = GitDiffPalette.lineForeground(for: kind).opacity(0.55)
            }
        }
        if trailingWSCount > 0 {
            let end = attr.endIndex
            let start = attr.index(end, offsetByCharacters: -trailingWSCount)
            if start < end {
                attr[start..<end].foregroundColor = GitDiffPalette.lineForeground(for: kind).opacity(0.55)
            }
        }

        // Apply intraline character diff highlight
        if let range = highlightRange,
           range.length > 0,
           (kind == .addition || kind == .deletion) {
            let utf16 = display.utf16
            let maxLen = utf16.count
            let loc = min(range.location, maxLen)
            let len = min(range.length, maxLen - loc)
            if len > 0 {
                let uStart = utf16.index(utf16.startIndex, offsetBy: loc)
                let uEnd = utf16.index(uStart, offsetBy: len)
                if let rStart = AttributedString.Index(uStart, within: attr),
                   let rEnd = AttributedString.Index(uEnd, within: attr),
                   rStart < rEnd {
                    attr[rStart..<rEnd].backgroundColor = kind == .addition
                        ? GitDiffPalette.addIntralineBg
                        : GitDiffPalette.delIntralineBg
                }
            }
        }

        return attr
    }
}

// MARK: - Workspace Tab Panel for Git Diff (opens as an in-window cmux tab, just like VS Code)

@MainActor
final class GitDiffPanel: Panel, ObservableObject {
    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .rightSidebarTool
    let diffKey: String
    let displayTitle: String
    let displayIcon: String? = "doc.text.magnifyingglass"

    @Published private(set) var diff: GitFileDiff?
    @Published private(set) var isLoading: Bool = true
    @Published private(set) var focusFlashToken: Int = 0
    private(set) var isClosed: Bool = false
    let scrollState = GitDiffScrollState()

    let onOpenFile: (() -> Void)?
    private var loadTask: Task<Void, Never>?

    init(
        diffKey: String,
        title: String,
        onOpenFile: (() -> Void)?,
        loader: @escaping @Sendable () async throws -> GitFileDiff
    ) {
        self.id = UUID()
        self.diffKey = diffKey
        self.displayTitle = title
        self.onOpenFile = onOpenFile
        reload(using: loader)
    }

    deinit {
        loadTask?.cancel()
    }

    func reload(using loader: @escaping @Sendable () async throws -> GitFileDiff) {
        isLoading = true
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await loader()
                guard !Task.isCancelled else { return }
                self.diff = loaded
                self.isLoading = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
            }
        }
    }

    func close() {
        isClosed = true
        loadTask?.cancel()
        loadTask = nil
    }

    func focus() {}
    func unfocus() {}

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {
        _ = reason
        guard NotificationPaneFlashSettings.isEnabled() else { return }
        focusFlashToken += 1
    }
}

struct GitDiffPanelView: View {
    @ObservedObject var panel: GitDiffPanel
    let resolvedChromeBackgroundColor: NSColor
    let onRequestPanelFocus: () -> Void

    @State private var focusFlashOpacity: Double = 0.0
    @State private var focusFlashAnimationGeneration: Int = 0

    var body: some View {
        GitDiffView(
            diff: panel.diff,
            isLoading: panel.isLoading,
            scrollState: panel.scrollState,
            onOpenFile: panel.onOpenFile,
            onClose: nil
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: resolvedChromeBackgroundColor))
        .overlay {
            WorkspaceAttentionFlashRingView(opacity: focusFlashOpacity)
        }
        .simultaneousGesture(TapGesture().onEnded { onRequestPanelFocus() })
        .onChange(of: panel.focusFlashToken) { _, _ in
            triggerFocusFlashAnimation()
        }
    }

    private func triggerFocusFlashAnimation() {
        focusFlashAnimationGeneration &+= 1
        let generation = focusFlashAnimationGeneration
        focusFlashOpacity = FocusFlashPattern.current.values.first ?? 0

        for segment in FocusFlashPattern.current.segments {
            DispatchQueue.main.asyncAfter(deadline: .now() + segment.delay) {
                guard focusFlashAnimationGeneration == generation else { return }
                withAnimation(segment.curve == .easeIn ? .easeIn(duration: segment.duration) : .easeOut(duration: segment.duration)) {
                    focusFlashOpacity = segment.targetOpacity
                }
            }
        }
    }
}
