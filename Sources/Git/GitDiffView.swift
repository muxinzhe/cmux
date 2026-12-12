import AppKit
import CmuxFoundation
import SwiftUI

struct GitDiffView: View {
    let diff: GitFileDiff?
    let isLoading: Bool
    var onOpenFile: (() -> Void)?
    var onClose: (() -> Void)?

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared

    var body: some View {
        VStack(spacing: 0) {
            if let diff {
                headerBar(diff: diff)
                Divider()
                contentBody(diff: diff)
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
    }

    private func headerBar(diff: GitFileDiff) -> some View {
        HStack(spacing: 8) {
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
            if diff.additions > 0 || diff.deletions > 0 {
                HStack(spacing: 4) {
                    if diff.additions > 0 {
                        Text("+\(diff.additions)")
                            .cmuxFont(size: 10, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Color(red: 0.35, green: 0.78, blue: 0.45))
                    }
                    if diff.deletions > 0 {
                        Text("-\(diff.deletions)")
                            .cmuxFont(size: 10, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Color(red: 0.94, green: 0.38, blue: 0.38))
                    }
                }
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

    @ViewBuilder
    private func contentBody(diff: GitFileDiff) -> some View {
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
        } else {
            GitDiffTextViewRepresentable(diff: diff, fontRevision: fontScale.revision)
        }
    }
}

/// High-performance AppKit NSTextView renderer for unified diffs.
/// Renders thousands of lines instantaneously with native scrolling, text selection,
/// and live font synchronization with Ghostty monospace font + GlobalFontMagnification.
private struct GitDiffTextViewRepresentable: NSViewRepresentable {
    let diff: GitFileDiff
    let fontRevision: UInt64

    final class Coordinator {
        var lastDiff: GitFileDiff?
        var lastFontRevision: UInt64 = 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = true
        textView.allowsUndo = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = []
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        scrollView.documentView = textView
        applyDiff(diff, to: textView)
        context.coordinator.lastDiff = diff
        context.coordinator.lastFontRevision = fontRevision
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let diffChanged = context.coordinator.lastDiff != diff
        let fontChanged = context.coordinator.lastFontRevision != fontRevision
        guard (diffChanged || fontChanged),
              let textView = scrollView.documentView as? NSTextView else {
            return
        }
        context.coordinator.lastDiff = diff
        context.coordinator.lastFontRevision = fontRevision
        applyDiff(diff, to: textView)
        if diffChanged {
            textView.scroll(NSPoint.zero)
        }
    }

    private func applyDiff(_ diff: GitFileDiff, to textView: NSTextView) {
        let font = CmuxCodeFontResolver.terminalFont(weight: .regular)
        let gutterColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55)
        let metaColor = NSColor.secondaryLabelColor
        let hunkFg = NSColor(srgbRed: 0.35, green: 0.65, blue: 0.95, alpha: 1.0)
        let hunkBg = NSColor(srgbRed: 0.22, green: 0.52, blue: 0.88, alpha: 0.14)
        let addFg = NSColor(srgbRed: 0.25, green: 0.78, blue: 0.42, alpha: 1.0)
        let addBg = NSColor(srgbRed: 0.18, green: 0.70, blue: 0.34, alpha: 0.14)
        let delFg = NSColor(srgbRed: 0.94, green: 0.38, blue: 0.38, alpha: 1.0)
        let delBg = NSColor(srgbRed: 0.90, green: 0.26, blue: 0.28, alpha: 0.14)
        let contextFg = NSColor.labelColor.withAlphaComponent(0.9)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2

        let result = NSMutableAttributedString()
        result.beginEditing()
        for (idx, line) in diff.lines.enumerated() {
            let oldStr = line.oldLineNumber.map { String(format: "%4d", $0) } ?? "    "
            let newStr = line.newLineNumber.map { String(format: "%4d", $0) } ?? "    "
            let gutter = "\(oldStr) \(newStr)  "

            let fg: NSColor
            let bg: NSColor?
            switch line.kind {
            case .meta:
                fg = metaColor
                bg = nil
            case .hunkHeader:
                fg = hunkFg
                bg = hunkBg
            case .context:
                fg = contextFg
                bg = nil
            case .addition:
                fg = addFg
                bg = addBg
            case .deletion:
                fg = delFg
                bg = delBg
            }

            var gutterAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: gutterColor,
                .paragraphStyle: paragraph
            ]
            var textAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fg,
                .paragraphStyle: paragraph
            ]
            if let bg {
                gutterAttrs[.backgroundColor] = bg
                textAttrs[.backgroundColor] = bg
            }

            result.append(NSAttributedString(string: gutter, attributes: gutterAttrs))
            let suffix = idx + 1 < diff.lines.count ? "\n" : ""
            result.append(NSAttributedString(string: line.text + suffix, attributes: textAttrs))
        }

        if diff.isTruncated {
            result.append(NSAttributedString(
                string: "\n… diff truncated for performance …",
                attributes: [.font: font, .foregroundColor: metaColor]
            ))
        }
        result.endEditing()

        textView.textStorage?.setAttributedString(result)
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
