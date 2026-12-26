import AppKit
import SwiftUI

/// Pure-native TextKit 1 Markdown preview view.
/// Zero WebKit; supports full-document selection, native Cmd+F find bar,
/// GFM tables, syntax-highlighted code blocks with hover Copy button,
/// async local/SSH/HTTP image loading, heading outline navigation, and
/// 0ms tab-switch caching.
struct NativeMarkdownPreviewView: NSViewRepresentable {
    @ObservedObject var panel: FilePreviewPanel
    let isVisibleInUI: Bool
    let isDark: Bool
    let backgroundColor: NSColor
    let drawsBackground: Bool
    let onRequestPanelFocus: () -> Void
    let onOpenRelativePath: (String) -> Void

    static func clearImageCache() {
        Coordinator.clearImageCache()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            panel: panel,
            onRequestPanelFocus: onRequestPanelFocus,
            onOpenRelativePath: onOpenRelativePath
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.isHidden = !isVisibleInUI
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = drawsBackground
        scrollView.backgroundColor = drawsBackground ? backgroundColor : .clear

        // Explicit TextKit 1 stack (never TextKit 2) with non-contiguous layout so
        // large Markdown documents never stall the main thread laying out offscreen pages.
        let storage = NSTextStorage()
        let layoutManager = NativeMarkdownLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 760, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)

        let textView = NativeMarkdownTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = drawsBackground
        textView.backgroundColor = drawsBackground ? backgroundColor : .clear
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.delegate = context.coordinator
        textView.onPointerDown = onRequestPanelFocus
        textView.onCopyCodeBlock = { code in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
        textView.linkTextAttributes = [
            .cursor: NSCursor.pointingHand,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]

        scrollView.documentView = textView
        context.coordinator.attach(scrollView: scrollView, textView: textView, layoutManager: layoutManager)
        context.coordinator.updateIfNeeded(
            panel: panel,
            isVisibleInUI: isVisibleInUI,
            isDark: isDark,
            backgroundColor: backgroundColor,
            drawsBackground: drawsBackground
        )
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onRequestPanelFocus = onRequestPanelFocus
        context.coordinator.onOpenRelativePath = onOpenRelativePath
        context.coordinator.updateIfNeeded(
            panel: panel,
            isVisibleInUI: isVisibleInUI,
            isDark: isDark,
            backgroundColor: backgroundColor,
            drawsBackground: drawsBackground
        )
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.saveScrollPositionIfReady()
        coordinator.detach()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var panel: FilePreviewPanel?
        var onRequestPanelFocus: () -> Void
        var onOpenRelativePath: (String) -> Void

        private weak var scrollView: NSScrollView?
        private weak var textView: NativeMarkdownTextView?
        private weak var layoutManager: NativeMarkdownLayoutManager?

        private var lastRenderedRevision: Int?
        private var lastRenderedTheme: NativeMarkdownTheme?
        private var lastRenderedPanelID: UUID?
        private var renderTask: Task<Void, Never>?
        private var imageTasks: [Task<Void, Never>] = []
        private var headings: [NativeMarkdownHeading] = []
        private var resizeObserver: NSObjectProtocol?
        private var boundsObserver: NSObjectProtocol?
        private var hasAppliedInitialRender = false
        private var isRestoringScrollPosition = false
        private var pendingRestoredScrollOrigin: NSPoint?

        private static let imageCache: NSCache<NSString, NSData> = {
            let cache = NSCache<NSString, NSData>()
            cache.countLimit = 48
            cache.totalCostLimit = 24 * 1024 * 1024
            return cache
        }()

        static func clearImageCache() {
            imageCache.removeAllObjects()
        }

        init(
            panel: FilePreviewPanel,
            onRequestPanelFocus: @escaping () -> Void,
            onOpenRelativePath: @escaping (String) -> Void
        ) {
            self.panel = panel
            self.onRequestPanelFocus = onRequestPanelFocus
            self.onOpenRelativePath = onOpenRelativePath
        }

        deinit {
            renderTask?.cancel()
            imageTasks.forEach { $0.cancel() }
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
        }

        func detach() {
            renderTask?.cancel()
            renderTask = nil
            imageTasks.forEach { $0.cancel() }
            imageTasks.removeAll()
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
                self.resizeObserver = nil
            }
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            pendingRestoredScrollOrigin = nil
        }

        func saveScrollPositionIfReady() {
            guard hasAppliedInitialRender,
                  !isRestoringScrollPosition,
                  pendingRestoredScrollOrigin == nil,
                  let scrollView,
                  let textView,
                  let panel else { return }
            let clipView = scrollView.contentView
            guard clipView.bounds.width > 1,
                  clipView.bounds.height > 1,
                  textView.frame.height > 1 else { return }
            panel.savedMarkdownScrollOrigin = clipView.bounds.origin
        }

        fileprivate func attach(
            scrollView: NSScrollView,
            textView: NativeMarkdownTextView,
            layoutManager: NativeMarkdownLayoutManager
        ) {
            self.scrollView = scrollView
            self.textView = textView
            self.layoutManager = layoutManager
            scrollView.contentView.postsFrameChangedNotifications = true
            scrollView.contentView.postsBoundsChangedNotifications = true
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateReadableInsets()
                }
            }
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.saveScrollPositionIfReady()
                }
            }
            updateReadableInsets()
        }

        func updateReadableInsets() {
            guard let scrollView, let textView else { return }
            let availableWidth = scrollView.contentView.bounds.width
            guard availableWidth > 0 else { return }
            let maxReadableWidth: CGFloat = 860
            let horizontalInset: CGFloat = availableWidth > maxReadableWidth + 64
                ? floor((availableWidth - maxReadableWidth) / 2)
                : 28
            let target = NSSize(width: max(20, horizontalInset), height: 24)
            let insetsChanged = textView.textContainerInset != target
            if insetsChanged {
                textView.textContainerInset = target
            }
            if abs(textView.frame.width - availableWidth) > 0.5 || insetsChanged {
                let minHeight = scrollView.contentView.bounds.height
                textView.setFrameSize(NSSize(width: availableWidth, height: max(textView.frame.height, minHeight)))
                if let tc = textView.textContainer {
                    let containerWidth = max(120, availableWidth - target.width * 2)
                    if abs(tc.size.width - containerWidth) > 0.5 {
                        tc.size = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
                    }
                }
            }
            applyPendingScrollRestoreIfReady()
        }

        private func applyPendingScrollRestoreIfReady() {
            guard let targetOrigin = pendingRestoredScrollOrigin,
                  let scrollView,
                  let textView else { return }
            let clipView = scrollView.contentView
            guard clipView.bounds.width > 1, clipView.bounds.height > 1 else { return }

            let width = max(clipView.bounds.width, textView.frame.width)
            if let lm = textView.layoutManager, let tc = textView.textContainer {
                lm.ensureLayout(for: tc)
                let used = lm.usedRect(for: tc)
                let neededHeight = max(clipView.bounds.height, used.height + textView.textContainerInset.height * 2)
                if textView.frame.height + 0.5 < neededHeight || abs(textView.frame.width - width) > 0.5 {
                    textView.setFrameSize(NSSize(width: width, height: max(textView.frame.height, neededHeight)))
                }
            }
            scrollView.layoutSubtreeIfNeeded()

            isRestoringScrollPosition = true
            let constrained = clipView.constrainBoundsRect(
                NSRect(origin: targetOrigin, size: clipView.bounds.size)
            )
            clipView.scroll(to: constrained.origin)
            scrollView.reflectScrolledClipView(clipView)
            isRestoringScrollPosition = false
            pendingRestoredScrollOrigin = nil
            panel?.savedMarkdownScrollOrigin = constrained.origin
        }

        func updateIfNeeded(
            panel: FilePreviewPanel,
            isVisibleInUI: Bool,
            isDark: Bool,
            backgroundColor: NSColor,
            drawsBackground: Bool
        ) {
            if let previousPanel = self.panel, previousPanel.id != panel.id {
                saveScrollPositionIfReady()
                hasAppliedInitialRender = false
                pendingRestoredScrollOrigin = nil
            }
            self.panel = panel
            if let scrollView {
                scrollView.isHidden = !isVisibleInUI
                scrollView.drawsBackground = drawsBackground
                scrollView.backgroundColor = drawsBackground ? backgroundColor : .clear
            }
            if let textView {
                textView.drawsBackground = drawsBackground
                textView.backgroundColor = drawsBackground ? backgroundColor : .clear
                panel.markdownTextView = textView
            }

            // Skip work while hidden (e.g. switched to Source mode or another tab).
            guard isVisibleInUI else { return }

            let terminalFont = CmuxCodeFontResolver.terminalFont(weight: .regular)
            let configuredFamily = terminalFont.familyName ?? ""
            let theme = NativeMarkdownTheme(
                isDark: isDark,
                baseFontSize: terminalFont.pointSize,
                codeFontFamily: configuredFamily
            )
            layoutManager?.theme = theme

            // 0ms fast path: skip re-render when panel, content revision, and theme match.
            if lastRenderedPanelID == panel.id,
               lastRenderedRevision == panel.textContentRevision,
               lastRenderedTheme == theme {
                return
            }

            lastRenderedPanelID = panel.id
            lastRenderedRevision = panel.textContentRevision
            lastRenderedTheme = theme

            let markdown = panel.textContent
            let basePath = panel.displayFilePath
            let isRemote = panel.isInMemoryRemoteFile
            let remoteLoader = panel.remoteBinaryDataLoader

            renderTask?.cancel()
            imageTasks.forEach { $0.cancel() }
            imageTasks.removeAll()

            renderTask = Task.detached(priority: .userInitiated) { [weak self] in
                let result = NativeMarkdownDocumentBuilder.build(markdown: markdown, theme: theme)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.applyRenderResult(
                        result,
                        basePath: basePath,
                        isRemote: isRemote,
                        remoteLoader: remoteLoader
                    )
                }
            }
        }

        private func applyRenderResult(
            _ result: NativeMarkdownRenderResult,
            basePath: String,
            isRemote: Bool,
            remoteLoader: (@Sendable (String) async throws -> Data)?
        ) {
            guard let textView, let storage = textView.textStorage else { return }
            let targetOrigin = hasAppliedInitialRender
                ? (scrollView?.contentView.bounds.origin ?? .zero)
                : (panel?.savedMarkdownScrollOrigin ?? .zero)

            isRestoringScrollPosition = true
            storage.beginEditing()
            storage.setAttributedString(result.attributedString)
            storage.endEditing()

            self.headings = result.headings
            textView.codeBlocks = result.codeBlocks
            hasAppliedInitialRender = true

            updateReadableInsets()
            // Defer sizeToFit to the next runloop turn using non-contiguous layout so
            // switching into preview never stalls the click event on large documents.
            if let scrollView {
                let width = max(scrollView.contentView.bounds.width, textView.frame.width)
                let minHeight = scrollView.contentView.bounds.height
                if textView.frame.height < minHeight || abs(textView.frame.width - width) > 0.5 {
                    textView.setFrameSize(NSSize(width: width, height: max(textView.frame.height, minHeight)))
                }
                if targetOrigin.y > 0.5 || targetOrigin.x > 0.5 {
                    pendingRestoredScrollOrigin = targetOrigin
                    isRestoringScrollPosition = false
                    applyPendingScrollRestoreIfReady()
                    if pendingRestoredScrollOrigin != nil {
                        DispatchQueue.main.async { [weak self] in
                            self?.applyPendingScrollRestoreIfReady()
                        }
                    }
                } else {
                    let clipView = scrollView.contentView
                    let constrained = clipView.constrainBoundsRect(
                        NSRect(origin: targetOrigin, size: clipView.bounds.size)
                    )
                    clipView.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clipView)
                    isRestoringScrollPosition = false
                }
            } else {
                isRestoringScrollPosition = false
            }

            // Load images asynchronously without ever blocking initial render.
            for request in result.imageRequests {
                guard let attachment = result.imageAttachments[request.id] else { continue }
                let task = Task.detached(priority: .utility) { [weak self] in
                    let data = await Self.loadImageData(
                        source: request.source,
                        basePath: basePath,
                        isRemote: isRemote,
                        remoteLoader: remoteLoader
                    )
                    guard !Task.isCancelled, let data else { return }
                    await MainActor.run { [weak self] in
                        guard let self,
                              let rawImage = NSImage(data: data),
                              let textView = self.textView,
                              let storage = textView.textStorage else { return }
                        let maxWidth = max(240, (textView.textContainer?.size.width ?? 760) - 24)
                        let scaled = Self.scaledImage(
                            rawImage,
                            maxWidth: min(maxWidth, request.maxDisplayWidth ?? maxWidth),
                            maxHeight: request.maxDisplayHeight
                        )
                        attachment.image = scaled
                        attachment.bounds = NSRect(origin: .zero, size: scaled.size)
                        if request.utf16Location < storage.length {
                            let range = NSRange(location: request.utf16Location, length: 1)
                            textView.layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
                            textView.layoutManager?.invalidateDisplay(forCharacterRange: range)
                        }
                    }
                }
                imageTasks.append(task)
            }
        }

        func scrollTo(utf16Location: Int) {
            guard let textView, let storage = textView.textStorage, storage.length > 0 else { return }
            pendingRestoredScrollOrigin = nil
            let clamped = min(max(0, utf16Location), storage.length - 1)
            let range = NSRange(location: clamped, length: 0)
            textView.scrollRangeToVisible(range)
            if let lm = textView.layoutManager, let tc = textView.textContainer, let scrollView {
                let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: clamped, length: 1), actualCharacterRange: nil)
                let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                let targetY = max(0, rect.minY + textView.textContainerInset.height - 20)
                let target = NSPoint(x: 0, y: targetY)
                scrollView.contentView.scroll(to: target)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                panel?.savedMarkdownScrollOrigin = scrollView.contentView.bounds.origin
            }
        }

        // MARK: - NSTextViewDelegate (Links)

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let rawString: String
            if let url = link as? URL {
                rawString = url.absoluteString
            } else if let str = link as? String {
                rawString = str
            } else {
                return false
            }

            // 1. In-document heading anchor
            if rawString.hasPrefix("#") {
                let targetSlug = String(rawString.dropFirst()).lowercased()
                if let match = headings.first(where: { $0.slug == targetSlug }) {
                    scrollTo(utf16Location: match.utf16Location)
                    return true
                }
                return true
            }

            // 2. External web / mailto link
            if let url = URL(string: rawString),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" || scheme == "mailto" {
                NSWorkspace.shared.open(url)
                return true
            }

            // 3. Relative or absolute file path -> open in cmux (works for both local & SSH)
            let basePath = panel?.displayFilePath ?? ""
            let resolved = Self.resolveRelativePath(rawString, relativeTo: basePath)
            onOpenRelativePath(resolved)
            return true
        }

        private static func resolveRelativePath(_ raw: String, relativeTo baseFilePath: String) -> String {
            let cleaned = raw.split(separator: "#", maxSplits: 1).first.map(String.init) ?? raw
            let decoded = cleaned.removingPercentEncoding ?? cleaned
            if decoded.hasPrefix("/") {
                return (decoded as NSString).standardizingPath
            }
            let baseDir = (baseFilePath as NSString).deletingLastPathComponent
            return ((baseDir as NSString).appendingPathComponent(decoded) as NSString).standardizingPath
        }

        private static func loadImageData(
            source: String,
            basePath: String,
            isRemote: Bool,
            remoteLoader: (@Sendable (String) async throws -> Data)?
        ) async -> Data? {
            if let url = URL(string: source),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                if let cached = imageCache.object(forKey: source as NSString) {
                    return cached as Data
                }
                if let (data, _) = try? await URLSession.shared.data(from: url) {
                    if data.count <= 8 * 1024 * 1024 {
                        imageCache.setObject(data as NSData, forKey: source as NSString, cost: data.count)
                    }
                    return data
                }
                return nil
            }

            let resolvedPath = resolveRelativePath(source, relativeTo: basePath)
            if isRemote {
                return try? await remoteLoader?(resolvedPath)
            } else {
                let url = URL(fileURLWithPath: resolvedPath, isDirectory: false)
                return try? Data(contentsOf: url)
            }
        }

        private static func scaledImage(
            _ image: NSImage,
            maxWidth: CGFloat,
            maxHeight: CGFloat? = nil
        ) -> NSImage {
            let original = image.size
            guard original.width > 0, original.height > 0 else { return image }
            var scale = min(1.0, maxWidth / original.width)
            if let maxHeight, maxHeight > 0 {
                scale = min(scale, maxHeight / original.height)
            }
            let targetSize = NSSize(
                width: max(1, floor(original.width * scale)),
                height: max(1, floor(original.height * scale))
            )
            if abs(targetSize.width - original.width) < 1 && abs(targetSize.height - original.height) < 1 {
                return image
            }
            let copy = image.copy() as? NSImage ?? image
            copy.size = targetSize
            return copy
        }
    }
}

// MARK: - Custom TextKit 1 LayoutManager (Code Cards, Inline Code Bubbles, Blockquote Bars, Rules)

private final class NativeMarkdownLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    var theme = NativeMarkdownTheme(isDark: true, baseFontSize: 14)

    override init() {
        super.init()
        self.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Distribute extra `lineHeightMultiple` leading equally above and below glyphs
    /// (CSS half-leading) instead of AppKit's default of placing all extra height on top.
    /// This keeps text vertically centered inside selection highlights and line boxes.
    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard let storage = layoutManager.textStorage, glyphRange.length > 0 else { return false }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphRange.location)
        guard charIndex < storage.length,
              let style = storage.attribute(.paragraphStyle, at: charIndex, effectiveRange: nil) as? NSParagraphStyle,
              style.lineHeightMultiple > 1.001 else {
            return false
        }
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        var hasAttachment = false
        storage.enumerateAttribute(.attachment, in: charRange, options: []) { value, _, stop in
            if value != nil {
                hasAttachment = true
                stop.pointee = true
            }
        }
        if hasAttachment { return false }

        let usedHeight = lineFragmentUsedRect.pointee.height
        let naturalHeight = usedHeight / style.lineHeightMultiple
        let extraLeading = usedHeight - naturalHeight
        guard extraLeading > 0.5 else { return false }

        let shift = round(extraLeading) / 2.0
        baselineOffset.pointee -= shift
        return true
    }

    private func inlinePillRect(
        for enclosingRect: NSRect,
        font: NSFont,
        padY: CGFloat,
        in container: NSTextContainer,
        origin: NSPoint
    ) -> NSRect {
        let glyphHeight = ceil(font.ascender - font.descender)
        let bubbleHeight = glyphHeight + padY * 2
        let probePoint = NSPoint(x: enclosingRect.minX + 0.5, y: enclosingRect.midY)
        let lineGlyph = glyphIndex(for: probePoint, in: container)
        let bubbleY: CGFloat
        if lineGlyph < numberOfGlyphs {
            let fragRect = lineFragmentRect(forGlyphAt: lineGlyph, effectiveRange: nil)
            let glyphLoc = location(forGlyphAt: lineGlyph)
            let baselineY = fragRect.minY + glyphLoc.y
            bubbleY = baselineY - font.ascender - padY + origin.y
        } else {
            bubbleY = enclosingRect.midY - bubbleHeight / 2 + origin.y
        }
        return NSRect(
            x: enclosingRect.minX + origin.x,
            y: bubbleY,
            width: enclosingRect.width,
            height: bubbleHeight
        )
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let containerWidth = container.size.width

        // 1. Code block rounded cards
        storage.enumerateAttribute(.cmuxMarkdownCodeBlock, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = self.boundingRect(forGlyphRange: glyphRange, in: container)
            rect.origin.x = origin.x
            rect.origin.y += origin.y - 4
            rect.size.width = containerWidth
            rect.size.height += 8
            let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            self.theme.codeBlockBackground.setFill()
            path.fill()
            self.theme.codeBlockBorder.setStroke()
            path.lineWidth = 1
            path.stroke()
        }

        // 2. Display math cards
        storage.enumerateAttribute(.cmuxMarkdownMathBlock, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = self.boundingRect(forGlyphRange: glyphRange, in: container)
            rect.origin.x = origin.x + 12
            rect.origin.y += origin.y - 4
            rect.size.width = max(0, containerWidth - 24)
            rect.size.height += 8
            let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            self.theme.mathBlockBackground.setFill()
            path.fill()
        }

        // 3. Inline code rounded bubbles — fit tightly around the glyph ascender/descender
        // anchored to the actual line baseline.
        storage.enumerateAttribute(.cmuxMarkdownInlineCode, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let font = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.monospacedSystemFont(ofSize: theme.baseFontSize - 1.2, weight: .regular)
            let padY: CGFloat = 2.0
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            self.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                let bubble = self.inlinePillRect(for: rect, font: font, padY: padY, in: container, origin: origin)
                let path = NSBezierPath(roundedRect: bubble, xRadius: 4, yRadius: 4)
                self.theme.inlineCodeBackground.setFill()
                path.fill()
            }
        }

        // 3b. <kbd> keycap rounded pills with border
        storage.enumerateAttribute(.cmuxMarkdownKbd, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let font = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.monospacedSystemFont(ofSize: theme.baseFontSize - 1.2, weight: .regular)
            let padY: CGFloat = 2.0
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            self.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                let bubble = self.inlinePillRect(for: rect, font: font, padY: padY, in: container, origin: origin)
                let path = NSBezierPath(roundedRect: bubble, xRadius: 4, yRadius: 4)
                self.theme.kbdBackground.setFill()
                path.fill()
                self.theme.kbdBorder.setStroke()
                path.lineWidth = 1
                path.stroke()
            }
        }

        // 3c. <mark> highlighter background
        storage.enumerateAttribute(.cmuxMarkdownMark, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let font = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.systemFont(ofSize: theme.baseFontSize)
            let padY: CGFloat = 2.0
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            self.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                let bubble = self.inlinePillRect(for: rect, font: font, padY: padY, in: container, origin: origin)
                let path = NSBezierPath(roundedRect: bubble, xRadius: 3, yRadius: 3)
                self.theme.markBackground.setFill()
                path.fill()
            }
        }

        // 4. Blockquote vertical accent bars
        storage.enumerateAttribute(.cmuxMarkdownBlockquoteDepth, in: charRange, options: []) { value, range, _ in
            guard let depth = value as? Int, depth > 0 else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = self.boundingRect(forGlyphRange: glyphRange, in: container)
            self.theme.blockquoteBarColor.setFill()
            for level in 0..<depth {
                let barRect = NSRect(
                    x: origin.x + CGFloat(level) * 16 + 2,
                    y: rect.minY + origin.y + 4,
                    width: 3,
                    height: max(0, rect.height - 8)
                )
                NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5).fill()
            }
        }

        // 5. H1 / H2 bottom divider line (drawn below the heading's used rect inside its paragraphSpacing)
        storage.enumerateAttribute(.cmuxMarkdownHeadingUnderline, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = self.boundingRect(forGlyphRange: glyphRange, in: container)
            let lineRect = NSRect(
                x: origin.x,
                y: rect.maxY + origin.y + 5,
                width: containerWidth,
                height: 1
            )
            self.theme.ruleColor.setFill()
            lineRect.fill()
        }

        // 6. Horizontal rule (---)
        storage.enumerateAttribute(.cmuxMarkdownHorizontalRule, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = self.boundingRect(forGlyphRange: glyphRange, in: container)
            let lineRect = NSRect(
                x: origin.x,
                y: rect.midY + origin.y,
                width: containerWidth,
                height: 1
            )
            self.theme.ruleColor.setFill()
            lineRect.fill()
        }
    }
}

// MARK: - Custom NSTextView with Hover Code-Block Copy Button

private final class NativeMarkdownTextView: NSTextView {
    var onPointerDown: (() -> Void)?
    var onCopyCodeBlock: ((String) -> Void)?
    var codeBlocks: [NativeMarkdownCodeBlock] = []

    private var trackingAreaRef: NSTrackingArea?
    private var hoveredBlock: NativeMarkdownCodeBlock?
    private lazy var copyButton: NSButton = {
        let btn = NSButton(title: "Copy", target: self, action: #selector(handleCopyTapped))
        btn.bezelStyle = .recessed
        btn.controlSize = .small
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.isHidden = true
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 4
        addSubview(btn)
        return btn
    }()
    private var resetCopyTitleGeneration: UInt64 = 0

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseDown(with event: NSEvent) {
        onPointerDown?()
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        updateHoveredCodeBlock(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoveredBlock = nil
        copyButton.isHidden = true
    }

    private func updateHoveredCodeBlock(at point: NSPoint) {
        guard !codeBlocks.isEmpty, let lm = layoutManager, let tc = textContainer else {
            copyButton.isHidden = true
            return
        }
        let origin = textContainerOrigin
        for block in codeBlocks {
            guard block.utf16Range.location + block.utf16Range.length <= (textStorage?.length ?? 0) else { continue }
            let glyphRange = lm.glyphRange(forCharacterRange: block.utf16Range, actualCharacterRange: nil)
            var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            rect.origin.x = origin.x
            rect.origin.y += origin.y - 4
            rect.size.width = tc.size.width
            rect.size.height += 8
            if rect.contains(point) {
                hoveredBlock = block
                let btnSize = NSSize(width: 56, height: 22)
                copyButton.frame = NSRect(
                    x: rect.maxX - btnSize.width - 8,
                    y: rect.minY + 6,
                    width: btnSize.width,
                    height: btnSize.height
                )
                copyButton.isHidden = false
                return
            }
        }
        hoveredBlock = nil
        copyButton.isHidden = true
    }

    @objc private func handleCopyTapped() {
        guard let block = hoveredBlock else { return }
        onCopyCodeBlock?(block.code)
        copyButton.title = "Copied"
        resetCopyTitleGeneration &+= 1
        let gen = resetCopyTitleGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.resetCopyTitleGeneration == gen else { return }
            self.copyButton.title = "Copy"
        }
    }
}
