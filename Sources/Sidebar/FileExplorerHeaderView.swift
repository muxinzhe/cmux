import AppKit
import CmuxAppKitSupportUI
import CmuxFoundation

/// Pure AppKit header bar with folder icon, path label, and VSCode-style inline actions
/// (New File, New Folder, Refresh, Collapse All).
final class FileExplorerHeaderView: NSView {
    struct Actions {
        var onNewFile: (() -> Void)?
        var onNewFolder: (() -> Void)?
        var onRefresh: (() -> Void)?
        var onRevealActiveFile: (() -> Void)?
        var onCollapseAll: (() -> Void)?
        var canMutate: Bool = false
        var canRefresh: Bool = false
        var canRevealActiveFile: Bool = false
        var canCollapseAll: Bool = false
    }

    private let iconView = CmuxResolvedIconImageView()
    private let pathLabel = NSTextField(labelWithString: "")
    private let actionsStack = NSStackView()
    private let newFileButton = FileExplorerHoverIconButton()
    private let newFolderButton = FileExplorerHoverIconButton()
    private let refreshButton = FileExplorerHoverIconButton()
    private let revealActiveFileButton = FileExplorerHoverIconButton()
    private let collapseAllButton = FileExplorerHoverIconButton()

    private var actions = Actions()
    private var pathTrailingToActionsConstraint: NSLayoutConstraint?
    private var pathTrailingToEdgeConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private var displayPath = ""
    private var quickSearchQuery: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false

        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        applyFonts()
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureActionButton(
            newFileButton,
            symbolName: "doc.badge.plus",
            tooltip: String(localized: "fileExplorer.header.newFile", defaultValue: "New File"),
            accessibilityIdentifier: "FileExplorer.header.newFileButton",
            action: #selector(handleNewFile)
        )
        configureActionButton(
            newFolderButton,
            symbolName: "folder.badge.plus",
            tooltip: String(localized: "fileExplorer.header.newFolder", defaultValue: "New Folder"),
            accessibilityIdentifier: "FileExplorer.header.newFolderButton",
            action: #selector(handleNewFolder)
        )
        configureActionButton(
            refreshButton,
            symbolName: "arrow.clockwise",
            tooltip: String(localized: "fileExplorer.header.refresh", defaultValue: "Refresh Explorer"),
            accessibilityIdentifier: "FileExplorer.header.refreshButton",
            action: #selector(handleRefresh)
        )
        configureActionButton(
            revealActiveFileButton,
            symbolName: "scope",
            tooltip: String(localized: "fileExplorer.header.revealActiveFile", defaultValue: "Reveal Active File in Explorer"),
            accessibilityIdentifier: "FileExplorer.header.revealActiveFileButton",
            action: #selector(handleRevealActiveFile)
        )
        configureActionButton(
            collapseAllButton,
            symbolName: "rectangle.compress.vertical",
            tooltip: String(localized: "fileExplorer.header.collapseAll", defaultValue: "Collapse Folders in Explorer"),
            accessibilityIdentifier: "FileExplorer.header.collapseAllButton",
            action: #selector(handleCollapseAll)
        )

        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 2
        actionsStack.detachesHiddenViews = true
        actionsStack.setContentHuggingPriority(.required, for: .horizontal)
        actionsStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionsStack.addArrangedSubview(newFileButton)
        actionsStack.addArrangedSubview(newFolderButton)
        actionsStack.addArrangedSubview(refreshButton)
        actionsStack.addArrangedSubview(revealActiveFileButton)
        actionsStack.addArrangedSubview(collapseAllButton)

        addSubview(iconView)
        addSubview(pathLabel)
        addSubview(actionsStack)

        let heightConstraint = heightAnchor.constraint(equalToConstant: RightSidebarChromeMetrics.secondaryBarHeight)
        self.heightConstraint = heightConstraint

        let pathTrailingToActionsConstraint = pathLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: actionsStack.leadingAnchor,
            constant: -6
        )
        let pathTrailingToEdgeConstraint = pathLabel.trailingAnchor.constraint(
            equalTo: trailingAnchor,
            constant: -8
        )
        self.pathTrailingToActionsConstraint = pathTrailingToActionsConstraint
        self.pathTrailingToEdgeConstraint = pathTrailingToEdgeConstraint

        NSLayoutConstraint.activate([
            heightConstraint,

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: RightSidebarChromeMetrics.contentIconLeadingPadding),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: RightSidebarChromeMetrics.contentIconFrameSize),
            iconView.heightAnchor.constraint(equalToConstant: RightSidebarChromeMetrics.contentIconFrameSize),

            pathLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: RightSidebarChromeMetrics.contentIconTextSpacing),
            pathLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            actionsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            actionsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        pathTrailingToActionsConstraint.isActive = false
        pathTrailingToEdgeConstraint.isActive = true
        applyHeaderState()
    }

    private func configureActionButton(
        _ button: NSButton,
        symbolName: String,
        tooltip: String,
        accessibilityIdentifier: String,
        action: Selector
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .regular)
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(config)
        button.contentTintColor = .secondaryLabelColor
        button.bezelStyle = .inline
        button.isBordered = false
        button.focusRingType = .none
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        button.setAccessibilityIdentifier(accessibilityIdentifier)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 22),
            button.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    func applyFonts() {
        pathLabel.font = GlobalFontMagnification.systemFont(ofSize: 11, weight: .medium)
        heightConstraint?.constant = RightSidebarChromeMetrics.secondaryBarHeight
    }

    @objc private func handleNewFile() { actions.onNewFile?() }
    @objc private func handleNewFolder() { actions.onNewFolder?() }
    @objc private func handleRefresh() { actions.onRefresh?() }
    @objc private func handleRevealActiveFile() { actions.onRevealActiveFile?() }
    @objc private func handleCollapseAll() { actions.onCollapseAll?() }

    func update(displayPath: String, actions: Actions) {
        self.actions = actions
        updateActionButtonsVisibility()
        guard self.displayPath != displayPath else { return }
        self.displayPath = displayPath
        applyHeaderState()
    }

    func update(displayPath: String, retry: (() -> Void)? = nil) {
        update(
            displayPath: displayPath,
            actions: Actions(
                onRefresh: retry,
                canRefresh: retry != nil
            )
        )
    }

    func updateQuickSearch(query: String?) {
        guard quickSearchQuery != query else { return }
        quickSearchQuery = query
        updateActionButtonsVisibility()
        applyHeaderState()
    }

    private func updateActionButtonsVisibility() {
        let hideAllActions = quickSearchQuery != nil
        let showMutate = !hideAllActions && actions.canMutate
        let showRefresh = !hideAllActions && actions.canRefresh
        let showReveal = !hideAllActions && actions.canRevealActiveFile
        let showCollapseAll = !hideAllActions && actions.canCollapseAll

        newFileButton.isHidden = !showMutate
        newFolderButton.isHidden = !showMutate
        refreshButton.isHidden = !showRefresh
        revealActiveFileButton.isHidden = !showReveal
        collapseAllButton.isHidden = !showCollapseAll

        let showsAnyAction = showMutate || showRefresh || showReveal || showCollapseAll
        actionsStack.isHidden = !showsAnyAction

        // Deactivate first so conflicting trailing constraints are never active together.
        let inactive = showsAnyAction ? pathTrailingToEdgeConstraint : pathTrailingToActionsConstraint
        let active = showsAnyAction ? pathTrailingToActionsConstraint : pathTrailingToEdgeConstraint
        inactive?.isActive = false
        active?.isActive = true
    }

    private func applyHeaderState() {
        assert(Thread.isMainThread, "AppKit image updates must run on the main thread")
        if let quickSearchQuery {
            iconView.apply(CmuxResolvedIconRequest(
                source: .systemSymbol(name: "magnifyingglass", accessibilityDescription: nil),
                size: NSSize(width: 14, height: 14),
                tintColor: .secondaryLabelColor,
                symbolWeight: .regular
            ))
            pathLabel.stringValue = "/" + quickSearchQuery
            pathLabel.toolTip = pathLabel.stringValue
        } else {
            iconView.apply(CmuxResolvedIconRequest(
                source: .systemSymbol(name: "folder.fill", accessibilityDescription: nil),
                size: NSSize(width: 14, height: 14),
                tintColor: .secondaryLabelColor,
                symbolWeight: .regular
            ))
            pathLabel.stringValue = displayPath
            pathLabel.toolTip = displayPath
        }
    }
}

/// AppKit icon button with VS Code-style rounded hover highlight, press feedback,
/// and pointing-hand cursor.
private final class FileExplorerHoverIconButton: NSButton {
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var didPushCursor = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                isHovered = false
                updateCursor(false)
            }
            updateHoverChrome()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled else { return }
        isHovered = true
        updateCursor(true)
        updateHoverChrome()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateCursor(false)
        updateHoverChrome()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isHovered = false
            updateCursor(false)
            updateHoverChrome()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
        super.mouseDown(with: event)
        updateHoverChrome()
    }

    private func updateHoverChrome() {
        guard isEnabled else {
            layer?.backgroundColor = NSColor.clear.cgColor
            contentTintColor = .secondaryLabelColor
            return
        }
        layer?.backgroundColor = isHovered
            ? NSColor.labelColor.withAlphaComponent(0.10).cgColor
            : NSColor.clear.cgColor
        contentTintColor = isHovered ? .labelColor : .secondaryLabelColor
    }

    private func updateCursor(_ active: Bool) {
        if active && !didPushCursor {
            NSCursor.pointingHand.push()
            didPushCursor = true
        } else if !active && didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }
    }
}
