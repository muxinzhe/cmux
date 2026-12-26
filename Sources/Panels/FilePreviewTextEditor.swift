import AppKit
import CmuxFoundation
import CmuxSettings
import CmuxSettingsUI
import CmuxSyntaxHighlighting
import SwiftUI

@MainActor
protocol FilePreviewTextEditingPanel: AnyObject {
    var textContent: String { get }
    var textContentRevision: Int { get }

    func attachTextView(_ textView: NSTextView)
    func retryPendingFocus()
    func updateTextContent(_ nextContent: String)
    @discardableResult
    func saveTextContent() -> Task<Void, Never>?
}

extension FilePreviewTextEditingPanel {
    var textContentRevision: Int { 0 }
}

/// Persists and restores `FilePreviewPanel` text-editor scroll position and selection
/// across workspace and tab switches (when SwiftUI dismantles and recreates the scroll view).
/// Kept non-generic so NotificationCenter observer teardown in `deinit` avoids Swift's
/// generic actor-isolated deinit optimizer issues.
@MainActor
final class FilePreviewScrollPersistenceHelper {
    private weak var scrollView: NSScrollView?
    private weak var textView: NSTextView?
    private weak var panel: FilePreviewPanel?
    private var boundsObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private var pendingRestoredOrigin: NSPoint?
    var isSuspended = false

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
        }
    }

    func attach(scrollView: NSScrollView, textView: NSTextView, panel: FilePreviewPanel?) {
        detach()
        self.scrollView = scrollView
        self.textView = textView
        self.panel = panel

        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true

        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleBoundsDidChange()
            }
        }
        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyPendingRestoreIfReady()
            }
        }
    }

    func detach() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
            self.frameObserver = nil
        }
        pendingRestoredOrigin = nil
        scrollView = nil
        textView = nil
        panel = nil
    }

    func updatePanel(_ nextPanel: FilePreviewPanel?) {
        panel = nextPanel
    }

    func cancelPendingRestore() {
        pendingRestoredOrigin = nil
    }

    func restoreSelectionIfAvailable(in textView: NSTextView, from panel: FilePreviewPanel) {
        guard let savedRanges = panel.savedTextEditorSelectedRanges, !savedRanges.isEmpty else { return }
        let contentLength = (textView.string as NSString).length
        let clamped = savedRanges.map { range -> NSValue in
            let location = min(max(0, range.location), contentLength)
            let length = min(max(0, range.length), contentLength - location)
            return NSValue(range: NSRange(location: location, length: length))
        }
        isSuspended = true
        textView.setSelectedRanges(clamped, affinity: .downstream, stillSelecting: false)
        isSuspended = false
    }

    func armRestore(from panel: FilePreviewPanel) {
        guard let savedOrigin = panel.savedTextEditorScrollOrigin else {
            pendingRestoredOrigin = nil
            return
        }
        pendingRestoredOrigin = savedOrigin
        applyPendingRestoreIfReady()
        if pendingRestoredOrigin != nil {
            DispatchQueue.main.async { [weak self] in
                self?.applyPendingRestoreIfReady()
            }
        }
    }

    func applyPendingRestoreIfReady() {
        guard let targetOrigin = pendingRestoredOrigin,
              let scrollView,
              let textView else { return }
        let clipView = scrollView.contentView
        guard clipView.bounds.width > 1, clipView.bounds.height > 1 else { return }

        if let lm = textView.layoutManager, let tc = textView.textContainer {
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            let insetHeight = textView.textContainerInset.height * 2
            let neededHeight = max(clipView.bounds.height, used.height + insetHeight)
            if textView.frame.height + 0.5 < neededHeight {
                textView.setFrameSize(NSSize(width: max(textView.frame.width, clipView.bounds.width), height: neededHeight))
            }
        }
        scrollView.layoutSubtreeIfNeeded()

        isSuspended = true
        let constrained = clipView.constrainBoundsRect(
            NSRect(origin: targetOrigin, size: clipView.bounds.size)
        )
        clipView.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(clipView)
        isSuspended = false
        pendingRestoredOrigin = nil
        panel?.savedTextEditorScrollOrigin = constrained.origin
    }

    func saveSelection(from textView: NSTextView) {
        guard !isSuspended, pendingRestoredOrigin == nil else { return }
        panel?.savedTextEditorSelectedRanges = textView.selectedRanges.map(\.rangeValue)
    }

    func saveCurrentState() {
        guard !isSuspended,
              pendingRestoredOrigin == nil,
              let scrollView,
              let textView,
              let panel else { return }
        let clipView = scrollView.contentView
        guard clipView.bounds.width > 1,
              clipView.bounds.height > 1,
              textView.frame.height > 1 else { return }
        panel.savedTextEditorScrollOrigin = clipView.bounds.origin
        panel.savedTextEditorSelectedRanges = textView.selectedRanges.map(\.rangeValue)
    }

    private func handleBoundsDidChange() {
        guard !isSuspended,
              pendingRestoredOrigin == nil,
              let scrollView,
              let textView,
              let panel else { return }
        let clipView = scrollView.contentView
        guard clipView.bounds.width > 1,
              clipView.bounds.height > 1,
              textView.frame.height > 1 else { return }
        panel.savedTextEditorScrollOrigin = clipView.bounds.origin
    }
}

struct FilePreviewTextEditor<PanelModel>: NSViewRepresentable where PanelModel: ObservableObject & FilePreviewTextEditingPanel {
    @ObservedObject var panel: PanelModel
    let isVisibleInUI: Bool
    let themeBackgroundColor: NSColor
    let themeForegroundColor: NSColor
    let drawsBackground: Bool
    /// Opaque Ghostty panel color. The ruler is not a hole onto that
    /// surface, so it always paints this even when the text view is clear.
    let gutterBackgroundColor: NSColor
    /// Whether long lines soft-wrap at the editor's right edge. Sourced from
    /// the persisted `fileEditor.wordWrap` setting; updates apply live.
    let wordWrap: Bool
    /// Absolute path used only to resolve a highlight.js language.
    var filePath: String = ""

    @LiveSetting(\.fileEditor.syntaxHighlighting) private var syntaxHighlighting
    @LiveSetting(\.fileEditor.lineNumbers) private var lineNumbers
    @LiveSetting(\.fileEditor.indentGuides) private var indentGuides
    @LiveSetting(\.fileEditor.currentLineHighlight) private var currentLineHighlight
    @LiveSetting(\.fileEditor.tabWidth) private var tabWidth

    func makeCoordinator() -> Coordinator {
        Coordinator(
            panel: panel,
            filePath: filePath,
            editorSettings: FilePreviewEditorSettings(defaults: .standard)
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.isHidden = !isVisibleInUI
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = drawsBackground

        let textView = SavingTextView.makeFilePreviewTextView()
        textView.panel = panel
        textView.delegate = context.coordinator
        textView.onPreviewFontDidChange = { [weak coordinator = context.coordinator, weak textView] in
            guard let textView else { return }
            coordinator?.handlePreviewFontChange(in: textView)
        }
        textView.drawsBackground = drawsBackground
        textView.string = panel.textContent
        context.coordinator.lastAppliedContentRevision = panel.textContentRevision
        context.coordinator.isHighlightingVisible = isVisibleInUI
        panel.attachTextView(textView)

        scrollView.documentView = textView
        textView.applyFilePreviewWordWrap(wordWrap, scrollView: scrollView)
        Self.installChrome(on: scrollView, textView: textView)
        Self.applyTheme(
            to: scrollView,
            backgroundColor: themeBackgroundColor,
            foregroundColor: themeForegroundColor,
            drawsBackground: drawsBackground,
            gutterBackgroundColor: gutterBackgroundColor
        )
        Self.applyChromeSettings(
            to: scrollView,
            lineNumbers: lineNumbers,
            indentGuides: indentGuides,
            currentLineHighlight: currentLineHighlight,
            tabWidth: tabWidth
        )
        Self.refreshChrome(on: scrollView, textView: textView)
        context.coordinator.scrollPersistence.attach(
            scrollView: scrollView,
            textView: textView,
            panel: panel as? FilePreviewPanel
        )
        let revealedLine = isVisibleInUI && ((panel as? FilePreviewPanel)?.consumePendingLineRevealIfNeeded() == true)
        if revealedLine {
            context.coordinator.scrollPersistence.cancelPendingRestore()
        } else if let filePanel = panel as? FilePreviewPanel {
            context.coordinator.scrollPersistence.restoreSelectionIfAvailable(in: textView, from: filePanel)
            context.coordinator.scrollPersistence.armRestore(from: filePanel)
        }
        if isVisibleInUI {
            context.coordinator.scheduleHighlight(
                for: textView,
                enabled: syntaxHighlighting,
                defaultColor: themeForegroundColor,
                force: true
            )
        }
        return scrollView
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.scrollPersistence.saveCurrentState()
        coordinator.scrollPersistence.detach()
        coordinator.cancelHighlight()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let panelIdentity = ObjectIdentifier(panel)
        let panelChanged = context.coordinator.panelIdentity != panelIdentity
        if panelChanged {
            context.coordinator.scrollPersistence.saveCurrentState()
        }
        context.coordinator.filePath = filePath
        let becameVisible = isVisibleInUI && !context.coordinator.isHighlightingVisible
        context.coordinator.isHighlightingVisible = isVisibleInUI
        scrollView.isHidden = !isVisibleInUI
        Self.applyTheme(
            to: scrollView,
            backgroundColor: themeBackgroundColor,
            foregroundColor: themeForegroundColor,
            drawsBackground: drawsBackground,
            gutterBackgroundColor: gutterBackgroundColor
        )
        guard let textView = scrollView.documentView as? SavingTextView else { return }
        context.coordinator.panel = panel
        context.coordinator.panelIdentity = panelIdentity
        context.coordinator.scrollPersistence.updatePanel(panel as? FilePreviewPanel)
        textView.panel = panel
        textView.applyFilePreviewTextEditorInsets()
        textView.applyFilePreviewWordWrap(wordWrap, scrollView: scrollView)
        panel.attachTextView(textView)
        Self.applyChromeSettings(
            to: scrollView,
            lineNumbers: lineNumbers,
            indentGuides: indentGuides,
            currentLineHighlight: currentLineHighlight,
            tabWidth: tabWidth
        )

        let contentChanged = panelChanged || (panel.textContentRevision == 0
            ? textView.string != panel.textContent
            : context.coordinator.lastAppliedContentRevision != panel.textContentRevision)
        if contentChanged {
            let selectedRanges = textView.selectedRanges
            let visibleOrigin = scrollView.contentView.bounds.origin
            context.coordinator.isApplyingPanelUpdate = true
            context.coordinator.scrollPersistence.isSuspended = true
            textView.string = panel.textContent
            context.coordinator.scrollPersistence.isSuspended = false
            context.coordinator.isApplyingPanelUpdate = false
            context.coordinator.lastAppliedContentRevision = panel.textContentRevision
            if panelChanged, let filePanel = panel as? FilePreviewPanel {
                context.coordinator.scrollPersistence.restoreSelectionIfAvailable(in: textView, from: filePanel)
                context.coordinator.scrollPersistence.armRestore(from: filePanel)
            } else {
                let contentLength = (textView.string as NSString).length
                let clampedRanges = selectedRanges.map { value -> NSValue in
                    let range = value.rangeValue
                    let location = min(range.location, contentLength)
                    let length = min(range.length, contentLength - location)
                    return NSValue(range: NSRange(location: location, length: length))
                }
                textView.setSelectedRanges(clampedRanges, affinity: .downstream, stillSelecting: false)
                scrollView.layoutSubtreeIfNeeded()
                let clipView = scrollView.contentView
                let constrained = clipView.constrainBoundsRect(
                    NSRect(origin: visibleOrigin, size: clipView.bounds.size)
                )
                clipView.scroll(to: constrained.origin)
                scrollView.reflectScrolledClipView(clipView)
                context.coordinator.scrollPersistence.applyPendingRestoreIfReady()
            }
        } else if becameVisible {
            context.coordinator.scrollPersistence.applyPendingRestoreIfReady()
        }
        if isVisibleInUI {
            context.coordinator.scheduleHighlight(
                for: textView,
                enabled: syntaxHighlighting,
                defaultColor: themeForegroundColor,
                force: contentChanged
            )
        } else {
            context.coordinator.cancelHighlight()
        }
        Self.refreshChrome(on: scrollView, textView: textView)
        if isVisibleInUI {
            if (panel as? FilePreviewPanel)?.consumePendingLineRevealIfNeeded() == true {
                context.coordinator.scrollPersistence.cancelPendingRestore()
            }
        }
    }

    static func applyTheme(
        to scrollView: NSScrollView,
        backgroundColor: NSColor,
        foregroundColor: NSColor,
        drawsBackground: Bool,
        gutterBackgroundColor: NSColor? = nil
    ) {
        let resolvedBackgroundColor = drawsBackground ? backgroundColor : .clear
        scrollView.drawsBackground = drawsBackground
        scrollView.backgroundColor = resolvedBackgroundColor
        scrollView.contentView.drawsBackground = drawsBackground
        scrollView.contentView.backgroundColor = resolvedBackgroundColor
        if let textView = scrollView.documentView as? NSTextView {
            textView.drawsBackground = drawsBackground
            textView.backgroundColor = resolvedBackgroundColor
            // Do not set `textView.textColor` — that flattens token colors on every SwiftUI tick.
            textView.insertionPointColor = foregroundColor
            textView.typingAttributes[.foregroundColor] = foregroundColor
            if let font = textView.font {
                textView.typingAttributes[.font] = font
            }
            let tokenTheme = TokenTheme(appearance: textView.effectiveAppearance)
            if let overlay = FilePreviewEditorChromeOverlay.installed(in: textView) {
                overlay.currentLineColor = tokenTheme.currentLineFillColor
                overlay.indentGuideColor = tokenTheme.indentGuideColor
            }
            if let gutter = scrollView.verticalRulerView as? FilePreviewLineNumberGutterView {
                gutter.tokenTheme = tokenTheme
                // The ruler is a sibling of the document view, not a hole
                // onto the Ghostty surface. `backgroundColor` is often
                // `.clear` (glass / terminal show-through); paint the
                // composited panel color instead so numbers sit on the same
                // field as the text.
                let gutterFill = gutterBackgroundColor ?? backgroundColor
                gutter.editorBackgroundColor = gutterFill
                gutter.drawsEditorBackground = gutterFill.alphaComponent >= 0.999
            }
        }
    }

    static func installChrome(on scrollView: NSScrollView, textView: NSTextView) {
        if scrollView.verticalRulerView == nil {
            let gutter = FilePreviewLineNumberGutterView(scrollView: scrollView, orientation: .verticalRuler)
            gutter.clientView = textView
            scrollView.verticalRulerView = gutter
        }
        if FilePreviewEditorChromeOverlay.installed(in: textView) == nil {
            let overlay = FilePreviewEditorChromeOverlay(frame: textView.bounds)
            overlay.textView = textView
            overlay.autoresizingMask = [.width, .height]
            textView.addSubview(overlay)
        }
    }

    static func applyChromeSettings(
        to scrollView: NSScrollView,
        lineNumbers: Bool,
        indentGuides: Bool,
        currentLineHighlight: Bool,
        tabWidth: Int
    ) {
        scrollView.hasVerticalRuler = lineNumbers
        scrollView.rulersVisible = lineNumbers
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let catalog = FileEditorCatalogSection()
        let effectiveTabWidth = catalog.tabWidthRange.contains(tabWidth)
            ? tabWidth : catalog.tabWidth.defaultValue
        textView.applyFilePreviewTabWidth(effectiveTabWidth)
        guard let overlay = FilePreviewEditorChromeOverlay.installed(in: textView) else { return }
        overlay.showsCurrentLine = currentLineHighlight
        overlay.showsIndentGuides = indentGuides
        overlay.tabWidth = effectiveTabWidth
        overlay.needsDisplay = true
    }

    static func refreshChrome(
        on scrollView: NSScrollView,
        textView: NSTextView
    ) {
        // Skip all line-index maintenance while the ruler is hidden; the
        // gutter flags a full rebuild for when line numbers come back on.
        if scrollView.rulersVisible,
           let gutter = scrollView.verticalRulerView as? FilePreviewLineNumberGutterView {
            gutter.reloadLineIndex(from: textView.string, textFont: textView.font)
        }
        // The overlay geometry can change without a text change (for example
        // after wrapping or resizing), so frame synchronization is unconditional.
        FilePreviewEditorChromeOverlay.installed(in: textView)?.syncFrame(to: textView)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var panel: PanelModel
        fileprivate var panelIdentity: ObjectIdentifier
        var filePath: String
        var isApplyingPanelUpdate = false
        var lastAppliedContentRevision: Int?
        var isHighlightingVisible = false
        // `FilePreviewSyntaxStyler` owns the cancellable task and cancels it in
        // its own deinitializer. Keeping teardown in that owner also avoids an
        // actor-isolated generic deinitializer that older Swift optimizers can
        // crash while compiling the Release WMO build.
        private let styler = FilePreviewSyntaxStyler()
        let scrollPersistence = FilePreviewScrollPersistenceHelper()
        private let editorSettings: FilePreviewEditorSettings

        init(
            panel: PanelModel,
            filePath: String,
            editorSettings: FilePreviewEditorSettings
        ) {
            self.panel = panel
            self.panelIdentity = ObjectIdentifier(panel)
            self.filePath = filePath
            self.editorSettings = editorSettings
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingPanelUpdate,
                  let textView = notification.object as? NSTextView else { return }
            panel.updateTextContent(textView.string)
            lastAppliedContentRevision = panel.textContentRevision
            guard isHighlightingVisible else { return }
            scheduleHighlight(
                for: textView,
                enabled: editorSettings.isEnabled(
                    key: editorSettings.catalog.syntaxHighlighting.userDefaultsKey,
                    default: editorSettings.catalog.syntaxHighlighting.defaultValue
                ),
                defaultColor: textView.insertionPointColor,
                force: true
            )
            if let scrollView = textView.enclosingScrollView {
                FilePreviewTextEditor<PanelModel>.refreshChrome(
                    on: scrollView,
                    textView: textView
                )
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if !isApplyingPanelUpdate, !scrollPersistence.isSuspended {
                scrollPersistence.saveSelection(from: textView)
            }
            FilePreviewEditorChromeOverlay.installed(in: textView)?.needsDisplay = true
            if let gutter = textView.enclosingScrollView?.verticalRulerView
                as? FilePreviewLineNumberGutterView {
                gutter.needsDisplay = true
            }
        }

        func handlePreviewFontChange(in textView: NSTextView) {
            guard isHighlightingVisible else { return }
            textView.applyFilePreviewTabWidth(editorSettings.tabWidth)
            scheduleHighlight(
                for: textView,
                enabled: editorSettings.isEnabled(
                    key: editorSettings.catalog.syntaxHighlighting.userDefaultsKey,
                    default: editorSettings.catalog.syntaxHighlighting.defaultValue
                ),
                defaultColor: textView.insertionPointColor,
                force: true
            )
            if let scrollView = textView.enclosingScrollView {
                FilePreviewTextEditor<PanelModel>.refreshChrome(
                    on: scrollView,
                    textView: textView
                )
            }
        }

        func cancelHighlight() {
            styler.cancel()
        }

        func scheduleHighlight(
            for textView: NSTextView,
            enabled: Bool,
            defaultColor: NSColor,
            force: Bool
        ) {
            guard isHighlightingVisible else { return }
            styler.schedule(
                for: textView,
                contentRevision: panel.textContentRevision,
                filePath: filePath,
                enabled: enabled,
                defaultColor: defaultColor,
                theme: TokenTheme(appearance: textView.effectiveAppearance),
                force: force
            )
        }
    }
}

enum FilePreviewTextEditorLayout {
    static let textContainerInset = NSSize(width: 12, height: 10)
    static let lineFragmentPadding: CGFloat = 0
}

extension SavingTextView {
    /// Builds the File Preview text view configured for large plain-text files.
    ///
    /// File Preview opens files up to `FilePreviewPanel.maximumLoadedTextBytes` (16 MB), which can
    /// be hundreds of thousands of lines. Selection responsiveness on that content is the reason
    /// this configuration is centralized; see `manaflow-ai/cmux#4576`.
    static func makeFilePreviewTextView(
        wordWrapSettings: FilePreviewWordWrapSettings = FilePreviewWordWrapSettings(defaults: .standard)
    ) -> SavingTextView {
        // Build an EXPLICIT TextKit 1 stack so this view is never TextKit 2.
        //
        // A default `NSTextView()` is TextKit 2: selection/hit-testing then runs through
        // `NSTextSelectionNavigation`, whose work is O(N) in line-fragment count, so clicking or
        // drag-selecting in a large document pegs the main thread inside AppKit's modal
        // mouse-tracking loop and freezes the whole app (`manaflow-ai/cmux#4576`, `#5255`).
        //
        // Merely *reading* `.layoutManager` afterward — the previous mitigation — only drops the
        // view to TextKit 2 *compatibility* mode: `textLayoutManager` stays non-nil and the slow
        // selection path remains active (confirmed by live `sample` captures of the hung process).
        // Constructing the view from an `NSTextStorage` / `NSLayoutManager` / `NSTextContainer`
        // stack is the only way to guarantee `textLayoutManager == nil`, i.e. a pure TextKit 1 view
        // whose hit-testing uses `NSLayoutManager` (O(log N) with non-contiguous layout).
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        // Lazy glyph layout so multi-hundred-thousand-line documents still open instantly.
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(
            size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        )
        // No-wrap baseline; `applyFilePreviewWordWrap(_:scrollView:)` flips this live per the
        // `fileEditor.wordWrap` setting.
        textContainer.widthTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        let textView = SavingTextView(frame: .zero, textContainer: textContainer, wordWrapSettings: wordWrapSettings)
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesFindPanel = true
        textView.usesFindBar = true
        textView.usesFontPanel = false
        textView.applyCurrentPreviewFont()
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.applyFilePreviewTextEditorInsets()
        return textView
    }
}


final class SavingTextView: NSTextView {
    private static let defaultPreviewFontSize: CGFloat = 13
    private static let minimumPreviewFontSize: CGFloat = 8
    private static let maximumPreviewFontSize: CGFloat = 36
    private static let previewFontZoomShortcutActions: [KeyboardShortcutSettings.Action] = [
        .browserZoomIn,
        .browserZoomOut,
        .browserZoomReset,
    ]

    let wordWrapSettings: FilePreviewWordWrapSettings
    weak var panel: (any FilePreviewTextEditingPanel)?
    /// Fired after the preview font size changes so highlighting can
    /// re-apply token weights at the new size. Zoom writes a uniform
    /// `.font` across storage; without a forced restyle, keywords stay
    /// regular weight until the text or theme changes.
    var onPreviewFontDidChange: (() -> Void)?
    var appliedFilePreviewTabWidth: Int?
    var appliedFilePreviewTabStopInterval: CGFloat?
    private var previewFontSize: CGFloat = CmuxCodeFontResolver.terminalBaseFontSize
    private var hasUserZoomOverride: Bool = false
    private var pendingEditorShortcutChordPrefix: ShortcutStroke?
    private var fontMagnificationObserver: GlobalFontMagnificationChangeObserver?
    private var ghosttyFontObservers: [NSObjectProtocol] = []
    /// Creates a default editor backed by the app’s preference domain.
    convenience init() {
        self.init(frame: .zero, textContainer: nil)
    }

    /// Creates an editor using the app’s persisted word-wrap preference.
    override convenience init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        self.init(frame: frameRect, textContainer: container, wordWrapSettings: FilePreviewWordWrapSettings(defaults: .standard))
    }

    /// Creates an editor with an explicitly supplied word-wrap preference store.
    init(frame frameRect: NSRect, textContainer container: NSTextContainer?, wordWrapSettings: FilePreviewWordWrapSettings) {
        self.wordWrapSettings = wordWrapSettings
        super.init(frame: frameRect, textContainer: container)
        installFontMagnificationObserver()
    }

    /// Restores an archived editor using the app’s preference domain.
    required init?(coder: NSCoder) {
        wordWrapSettings = FilePreviewWordWrapSettings(defaults: .standard)
        super.init(coder: coder)
        installFontMagnificationObserver()
    }

    deinit {
        for observer in ghosttyFontObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installFontMagnificationObserver() {
        fontMagnificationObserver = GlobalFontMagnificationChangeObserver { [weak self] in
            self?.syncTerminalFontIfUnzoomedAndApply()
        }
        let center = NotificationCenter.default
        ghosttyFontObservers.append(center.addObserver(
            forName: .ghosttyConfigDidReload,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncTerminalFontIfUnzoomedAndApply()
            }
        })
        ghosttyFontObservers.append(center.addObserver(
            forName: .ghosttyTerminalFontSizeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncTerminalFontIfUnzoomedAndApply()
            }
        })
    }

    private func syncTerminalFontIfUnzoomedAndApply() {
        if !hasUserZoomOverride {
            previewFontSize = CmuxCodeFontResolver.terminalBaseFontSize
        }
        applyCurrentPreviewFont()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clearPendingShortcutChordPrefixes()
        applyFilePreviewTextEditorInsets()
        panel?.retryPendingFocus()
    }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign {
            clearPendingShortcutChordPrefixes()
        }
        return didResign
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        if handleEditorShortcut(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func magnify(with event: NSEvent) {
        let factor = 1.0 + event.magnification
        guard factor.isFinite, factor > 0 else { return }
        adjustPreviewFontSize(by: factor)
    }

    override func scrollWheel(with event: NSEvent) {
        guard FilePreviewInteraction.hasZoomModifier(event) else {
            super.scrollWheel(with: event)
            return
        }
        adjustPreviewFontSize(by: FilePreviewInteraction.zoomFactor(forScroll: event))
    }

    override func smartMagnify(with event: NSEvent) {
        let defaultSize = CmuxCodeFontResolver.terminalBaseFontSize
        if previewFontSize == defaultSize {
            _ = setPreviewFontSize(18)
        } else {
            _ = resetPreviewFontSize()
        }
    }

    @discardableResult
    func zoomPreviewFontIn() -> Bool {
        adjustPreviewFontSize(by: FilePreviewInteraction.zoomStep)
    }

    @discardableResult
    func zoomPreviewFontOut() -> Bool {
        adjustPreviewFontSize(by: 1 / FilePreviewInteraction.zoomStep)
    }

    @discardableResult
    func resetPreviewFontSize() -> Bool {
        hasUserZoomOverride = false
        return setPreviewFontSize(CmuxCodeFontResolver.terminalBaseFontSize, isUserZoom: false)
    }

    @discardableResult
    private func adjustPreviewFontSize(by factor: CGFloat) -> Bool {
        setPreviewFontSize(previewFontSize * factor, isUserZoom: true)
    }

    @discardableResult
    private func setPreviewFontSize(_ nextFontSize: CGFloat, isUserZoom: Bool = true) -> Bool {
        let clamped = min(max(nextFontSize, Self.minimumPreviewFontSize), Self.maximumPreviewFontSize)
        guard clamped.isFinite else { return false }
        guard abs(clamped - previewFontSize) > 0.0001 else { return false }
        if isUserZoom {
            hasUserZoomOverride = true
        }
        previewFontSize = clamped
        applyCurrentPreviewFont()
        return true
    }

    func applyCurrentPreviewFont() {
        let nextFont = CmuxCodeFontResolver.font(baseSize: previewFontSize, weight: .regular)
        font = nextFont
        typingAttributes[.font] = nextFont
        if let storage = textStorage, storage.length > 0 {
            storage.addAttribute(.font, value: nextFont, range: NSRange(location: 0, length: storage.length))
        }
        FilePreviewEditorChromeOverlay.installed(in: self)?.needsDisplay = true
        onPreviewFontDidChange?()
    }

    private func clearPendingShortcutChordPrefixes() {
        pendingEditorShortcutChordPrefix = nil
    }

    private func handleEditorShortcut(_ event: NSEvent) -> Bool {
        if hasMarkedText(),
           shortcutRoutingShouldBypassForPrintableOptionText(event: event) {
            clearPendingShortcutChordPrefixes()
            return false
        }

        let candidates = editorShortcutCandidates()
        if let pendingPrefix = pendingEditorShortcutChordPrefix {
            pendingEditorShortcutChordPrefix = nil
            for candidate in candidates {
                guard candidate.shortcut.firstStroke == pendingPrefix,
                      let secondStroke = candidate.shortcut.secondStroke,
                      secondStroke.matches(event: event) else { continue }
                guard candidate.isAllowed(event) else { return false }
                candidate.perform()
                return true
            }
            return false
        }

        for candidate in candidates {
            let shortcut = candidate.shortcut
            if shortcut.secondStroke != nil {
                if shortcut.firstStroke.matches(event: event) {
                    guard candidate.isAllowed(event) else { return false }
                    pendingEditorShortcutChordPrefix = shortcut.firstStroke
                    return true
                }
                continue
            }
            if shortcut.matches(event: event) {
                guard candidate.isAllowed(event) else { return false }
                candidate.perform()
                return true
            }
        }
        return false
    }

    /// Combines save, zoom, and wrap actions for single-stroke and chord routing.
    private func editorShortcutCandidates() -> [
        (shortcut: StoredShortcut, isAllowed: (NSEvent) -> Bool, perform: () -> Void)
    ] {
        var candidates: [(shortcut: StoredShortcut, isAllowed: (NSEvent) -> Bool, perform: () -> Void)] = []
        let saveShortcut = KeyboardShortcutSettings.shortcut(for: .saveFilePreview)
        if !saveShortcut.isUnbound {
            candidates.append((saveShortcut, { _ in true }, { [weak self] in self?.panel?.saveTextContent() }))
        }
        for action in Self.previewFontZoomShortcutActions {
            let shortcut = KeyboardShortcutSettings.shortcut(for: action)
            guard !shortcut.isUnbound else { continue }
            candidates.append((
                shortcut,
                { [weak self] event in
                    self?.previewFontZoomShortcutWhenClauseAllows(action: action, event: event) ?? false
                },
                { [weak self] in self?.performPreviewFontZoomShortcutAction(action) }
            ))
        }
        return candidates + filePreviewWordWrapShortcutCandidates()
    }

    private func previewFontZoomShortcutWhenClauseAllows(
        action: KeyboardShortcutSettings.Action,
        event: NSEvent
    ) -> Bool {
        if window != nil, let appDelegate = AppDelegate.shared {
            return appDelegate.shortcutWhenClauseAllows(action: action, event: event)
        }
        return KeyboardShortcutSettings.effectiveWhenClause(for: action)
            .evaluate(Self.filePreviewTextEditorShortcutContext)
    }

    /// Focus snapshot used by an editor that has not been attached to a window.
    static var filePreviewTextEditorShortcutContext: ShortcutContext {
        ShortcutFocusState(
            browser: false,
            markdown: false,
            sidebar: false,
            filePreviewTextEditor: true
        ).context
    }

    private func performPreviewFontZoomShortcutAction(_ action: KeyboardShortcutSettings.Action) {
        switch action {
        case .browserZoomIn:
            _ = zoomPreviewFontIn()
        case .browserZoomOut:
            _ = zoomPreviewFontOut()
        case .browserZoomReset:
            _ = resetPreviewFontSize()
        default:
            break
        }
    }
}

extension FilePreviewPanel {
    func attachTextView(_ textView: NSTextView) {
        self.textView = textView
        focusCoordinator.register(root: textView, primaryResponder: textView, intent: .textEditor)
        FilePreviewLineRevealCoordinator.shared.register(self)
        consumePendingLineRevealIfNeeded()
    }

    @discardableResult
    func consumePendingLineRevealIfNeeded() -> Bool {
        guard previewMode == .text,
              let textView,
              !textView.string.isEmpty else { return false }
        guard let request = FilePreviewLineRevealCoordinator.shared.consume(for: filePath) else {
            return false
        }
        revealLineInTextView(
            textView,
            line: request.line,
            column: request.column,
            matchLength: request.length
        )
        return true
    }

    private func revealLineInTextView(
        _ textView: NSTextView,
        line targetLine: Int,
        column targetColumn: Int,
        matchLength: Int
    ) {
        let nsText = textView.string as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return }

        let clampedLine = max(1, targetLine)
        var currentLine = 1
        var lineStart = 0
        while currentLine < clampedLine && lineStart < totalLength {
            var lineEnd = 0
            var contentsEnd = 0
            nsText.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: lineStart, length: 0))
            if lineEnd <= lineStart { break }
            lineStart = lineEnd
            currentLine += 1
        }

        var lineStartOut = 0
        var lineEndOut = 0
        var contentsEndOut = 0
        let safeProbe = min(lineStart, totalLength)
        nsText.getLineStart(
            &lineStartOut,
            end: &lineEndOut,
            contentsEnd: &contentsEndOut,
            for: NSRange(location: safeProbe, length: 0)
        )

        let lineContentLen = max(0, contentsEndOut - lineStartOut)
        let lineString = nsText.substring(with: NSRange(location: lineStartOut, length: lineContentLen))
        let lineUTF8 = lineString.utf8
        let byteOffset = min(max(0, targetColumn - 1), lineUTF8.count)
        let utf8Index = lineUTF8.index(lineUTF8.startIndex, offsetBy: byteOffset)
        let colOffset = lineString.utf16.distance(from: lineString.utf16.startIndex, to: utf8Index)
        let selectionLocation = min(lineStartOut + colOffset, totalLength)
        let selectionLength = min(max(0, matchLength), max(0, contentsEndOut - selectionLocation))
        let targetRange = NSRange(location: selectionLocation, length: selectionLength)

        textView.setSelectedRange(targetRange)

        // Ensure layout is computed up to the target range, then center vertically in the scroll view.
        if let layoutManager = textView.layoutManager,
           let textContainer = textView.textContainer,
           let scrollView = textView.enclosingScrollView {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: targetRange, actualCharacterRange: nil)
            layoutManager.ensureLayout(forGlyphRange: glyphRange)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            rect.origin.x += textView.textContainerOrigin.x
            rect.origin.y += textView.textContainerOrigin.y

            let clipView = scrollView.contentView
            let visibleHeight = clipView.bounds.height
            let targetY = max(0, rect.midY - visibleHeight * 0.4)
            let targetOrigin = NSPoint(x: 0, y: targetY)
            let constrained = clipView.constrainBoundsRect(NSRect(origin: targetOrigin, size: clipView.bounds.size))
            clipView.scroll(to: constrained.origin)
            scrollView.reflectScrolledClipView(clipView)
            savedTextEditorScrollOrigin = constrained.origin
        } else {
            textView.scrollRangeToVisible(targetRange)
            if let scrollView = textView.enclosingScrollView {
                savedTextEditorScrollOrigin = scrollView.contentView.bounds.origin
            }
        }

        // Flash macOS native find indicator on the matched range (or the whole line when length == 0)
        let indicatorRange = targetRange.length > 0
            ? targetRange
            : NSRange(location: lineStartOut, length: lineContentLen)
        if indicatorRange.length > 0 {
            DispatchQueue.main.async { [weak textView] in
                guard let textView, textView.window != nil else { return }
                let len = (textView.string as NSString).length
                guard indicatorRange.location + indicatorRange.length <= len else { return }
                textView.showFindIndicator(for: indicatorRange)
            }
        }
    }

    @discardableResult
    func zoomTextPreviewIn() -> Bool {
        guard previewMode == .text,
              let textView = textView as? SavingTextView else { return false }
        return textView.zoomPreviewFontIn()
    }

    @discardableResult
    func zoomTextPreviewOut() -> Bool {
        guard previewMode == .text,
              let textView = textView as? SavingTextView else { return false }
        return textView.zoomPreviewFontOut()
    }

    @discardableResult
    func resetTextPreviewZoom() -> Bool {
        guard previewMode == .text,
              let textView = textView as? SavingTextView else { return false }
        return textView.resetPreviewFontSize()
    }
}

// MARK: - Find in the plain-text preview

extension FilePreviewPanel {
    /// Whether the text preview's native find bar is currently showing.
    ///
    /// Read live from the find bar's AppKit container so window-level find
    /// visibility (the Find menu's "Hide Find Bar" enablement) tracks real UI
    /// state, including the bar being dismissed with Escape or its Done
    /// button rather than through `hideFind()`.
    private var activeFindTextView: NSTextView? {
        if isMarkdownFile && isMarkdownPreviewMode {
            return markdownTextView
        }
        return textView
    }

    var isTextFindBarVisible: Bool {
        guard previewMode == .text else { return false }
        return activeFindTextView?.enclosingScrollView?.isFindBarVisible ?? false
    }

    /// Whether the text preview has a selection that "Use Selection for Find"
    /// can adopt as the search string.
    var canUseSelectionForFind: Bool {
        guard previewMode == .text, let tv = activeFindTextView else { return false }
        return tv.selectedRange().length > 0
    }

    /// Shows the native find bar and focuses its search field. A freshly
    /// opened bar is prefilled from the current selection; an already-visible
    /// bar keeps its in-progress query and only retakes focus.
    @discardableResult
    func startFind() -> Bool {
        guard previewMode == .text, let tv = activeFindTextView else { return false }
        let barAlreadyVisible = tv.enclosingScrollView?.isFindBarVisible ?? false
        if !barAlreadyVisible, tv.selectedRange().length > 0 {
            Self.performTextFindAction(.setSearchString, on: tv)
        }
        Self.performTextFindAction(.showFindInterface, on: tv)
        return true
    }

    func findNext() {
        guard previewMode == .text, let tv = activeFindTextView else { return }
        Self.performTextFindAction(.nextMatch, on: tv)
    }

    func findPrevious() {
        guard previewMode == .text, let tv = activeFindTextView else { return }
        Self.performTextFindAction(.previousMatch, on: tv)
    }

    /// Adopts the current selection as the find string without opening the bar.
    @discardableResult
    func useSelectionForFind() -> Bool {
        guard canUseSelectionForFind, let tv = activeFindTextView else { return false }
        Self.performTextFindAction(.setSearchString, on: tv)
        return true
    }

    /// Hides the find bar. When the bar's search field owned keyboard focus,
    /// focus returns to the document so the shortcut never leaves input
    /// stranded in a hidden control.
    func hideFind() {
        guard previewMode == .text,
              let tv = activeFindTextView,
              let scrollView = tv.enclosingScrollView,
              scrollView.isFindBarVisible else { return }
        let window = tv.window
        let findBarOwnedFocus: Bool = {
            guard let window,
                  let barView = scrollView.findBarView,
                  let responder = window.firstResponder as? NSView else { return false }
            return responder === barView || responder.isDescendant(of: barView)
        }()
        Self.performTextFindAction(.hideFindInterface, on: tv)
        if findBarOwnedFocus {
            window?.makeFirstResponder(tv)
        }
    }

    /// Dispatches an NSTextFinder action through the text view; the action
    /// travels as the sender tag, the same encoding menu items use.
    private static func performTextFindAction(_ action: NSTextFinder.Action, on textView: NSTextView) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        textView.performFindPanelAction(sender)
    }
}

/// Coordinates pending line/column reveal requests between search results and
/// live or newly created `FilePreviewPanel` text editors.
@MainActor
final class FilePreviewLineRevealCoordinator {
    static let shared = FilePreviewLineRevealCoordinator()

    struct Request {
        let line: Int
        let column: Int
        let length: Int
        let requestedAt: Date
    }

    private var pendingByPath: [String: Request] = [:]
    private let panels = NSHashTable<FilePreviewPanel>.weakObjects()
    private let expirationInterval: TimeInterval = 10

    private init() {}

    func register(_ panel: FilePreviewPanel) {
        panels.add(panel)
    }

    func hasPendingReveal(for filePath: String) -> Bool {
        guard !pendingByPath.isEmpty else { return false }
        let key = Self.canonicalPath(filePath)
        guard let request = pendingByPath[key] else { return false }
        if Date().timeIntervalSince(request.requestedAt) > expirationInterval {
            pendingByPath.removeValue(forKey: key)
            return false
        }
        return true
    }

    func requestReveal(filePath: String, line: Int, column: Int = 1, length: Int = 0) {
        let key = Self.canonicalPath(filePath)
        pendingByPath[key] = Request(
            line: max(1, line),
            column: max(1, column),
            length: max(0, length),
            requestedAt: Date()
        )
        for panel in panels.allObjects where
            Self.canonicalPath(panel.filePath) == key ||
            Self.canonicalPath(panel.displayFilePath) == key {
            if panel.isMarkdownPreviewMode {
                panel.setMarkdownPreviewMode(false)
            }
            panel.consumePendingLineRevealIfNeeded()
        }
    }

    func consume(for filePath: String) -> Request? {
        guard !pendingByPath.isEmpty else { return nil }
        let key = Self.canonicalPath(filePath)
        guard let request = pendingByPath.removeValue(forKey: key) else { return nil }
        guard Date().timeIntervalSince(request.requestedAt) <= expirationInterval else {
            return nil
        }
        return request
    }

    /// Pure string normalization — never touches the filesystem (`stat`/`getattrlist`),
    /// which would otherwise trigger macOS autofs stalls on remote `/home/...` paths.
    private static func canonicalPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
