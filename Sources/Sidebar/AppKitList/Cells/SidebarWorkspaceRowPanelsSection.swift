import AppKit
import CmuxAppKitSupportUI
import CmuxFoundation
import Foundation

/// Pure-AppKit Orca-style child panel list rendered under a workspace row header.
///
/// Each panel (terminal, browser, markdown, etc.) inside the workspace renders as
/// an indented, independently hoverable and clickable card showing:
/// - Leading status dot + panel icon + title
/// - Optional second line with directory / git branch subtitle
///
/// Clicking any card selects the workspace (if needed) and focuses that panel.
@MainActor
final class SidebarWorkspaceRowPanelsSection: NSView {
    static let leadingIndent: CGFloat = 10
    static let cardSpacing: CGFloat = 4

    private var cardsById: [UUID: SidebarWorkspaceRowPanelCardView] = [:]
    private var orderedCards: [SidebarWorkspaceRowPanelCardView] = []
    private var freeCards: [SidebarWorkspaceRowPanelCardView] = []

    override var isFlipped: Bool { true }

    func configure(
        panels: [SidebarWorkspaceSnapshotBuilder.PanelItem],
        isWorkspaceActive: Bool,
        isExpanded: Bool,
        model: SidebarWorkspaceRowModel,
        palette: SidebarRowPalette,
        onSelectPanel: @escaping (UUID) -> Void
    ) {
        guard isExpanded, !panels.isEmpty else {
            isHidden = true
            return
        }
        isHidden = false

        var nextCardsById: [UUID: SidebarWorkspaceRowPanelCardView] = [:]
        var nextOrderedCards: [SidebarWorkspaceRowPanelCardView] = []
        nextOrderedCards.reserveCapacity(panels.count)

        let incomingIds = Set(panels.map(\.id))
        for (id, card) in cardsById where !incomingIds.contains(id) {
            card.isHidden = true
            card.removeFromSuperview()
            freeCards.append(card)
        }

        for item in panels {
            let card: SidebarWorkspaceRowPanelCardView
            if let existing = cardsById[item.id] {
                card = existing
            } else if let recycled = freeCards.popLast() {
                card = recycled
                addSubview(card)
            } else {
                card = SidebarWorkspaceRowPanelCardView()
                addSubview(card)
            }
            card.isHidden = false
            card.configure(
                item: item,
                isWorkspaceActive: isWorkspaceActive,
                model: model,
                palette: palette,
                onSelect: { onSelectPanel(item.id) }
            )
            nextCardsById[item.id] = card
            nextOrderedCards.append(card)
        }

        cardsById = nextCardsById
        orderedCards = nextOrderedCards
        needsLayout = true
    }

    func resetForReuse() {
        for card in orderedCards {
            card.resetForReuse()
            card.isHidden = true
            card.removeFromSuperview()
            freeCards.append(card)
        }
        cardsById.removeAll(keepingCapacity: true)
        orderedCards.removeAll(keepingCapacity: true)
        isHidden = true
    }

    func measuredHeight(
        panels: [SidebarWorkspaceSnapshotBuilder.PanelItem],
        fontScale: CGFloat,
        magnificationPercent: Int
    ) -> CGFloat {
        guard !isHidden, !panels.isEmpty else { return 0 }
        var total: CGFloat = 0
        for (idx, item) in panels.enumerated() {
            if idx > 0 { total += Self.cardSpacing }
            let hasSubtitle = !(item.subtitle ?? "").isEmpty
            total += SidebarWorkspaceRowPanelCardView.cardHeight(
                hasSubtitle: hasSubtitle,
                fontScale: fontScale,
                magnificationPercent: magnificationPercent
            )
        }
        return ceil(total)
    }

    override func layout() {
        super.layout()
        guard !isHidden, !orderedCards.isEmpty else { return }
        let width = bounds.width
        let cardX = Self.leadingIndent
        let cardWidth = max(10, width - cardX)
        var y: CGFloat = 0
        for card in orderedCards where !card.isHidden {
            let height = card.preferredHeight
            card.frame = NSRect(x: cardX, y: y, width: cardWidth, height: height)
            y += height + Self.cardSpacing
        }
    }
}

/// One Orca-style clickable panel card inside `SidebarWorkspaceRowPanelsSection`.
@MainActor
private final class SidebarWorkspaceRowPanelCardView: NSView {
    private let backgroundLayerView = NSView()
    private let statusDotView = NSView()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")

    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isSelectedCard = false
    private var isDarkScheme = false
    private var accentColor: NSColor = .controlAccentColor
    private var onSelect: (() -> Void)?
    private(set) var preferredHeight: CGFloat = 30

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        backgroundLayerView.wantsLayer = true
        backgroundLayerView.layer?.cornerRadius = 8
        backgroundLayerView.layer?.cornerCurve = .continuous
        addSubview(backgroundLayerView)

        statusDotView.wantsLayer = true
        addSubview(statusDotView)

        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleField.maximumNumberOfLines = 1
        titleField.lineBreakMode = .byTruncatingTail
        titleField.drawsBackground = false
        titleField.isBezeled = false
        titleField.isEditable = false
        titleField.isSelectable = false
        addSubview(titleField)

        subtitleField.maximumNumberOfLines = 1
        subtitleField.lineBreakMode = .byTruncatingMiddle
        subtitleField.drawsBackground = false
        subtitleField.isBezeled = false
        subtitleField.isEditable = false
        subtitleField.isSelectable = false
        addSubview(subtitleField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func cardHeight(hasSubtitle: Bool, fontScale: CGFloat, magnificationPercent: Int) -> CGFloat {
        let titlePt = GlobalFontMagnification.scaledSize(11.5 * fontScale, percent: magnificationPercent)
        let row1 = ceil(titlePt * 1.32)
        guard hasSubtitle else {
            return ceil(6 + row1 + 6)
        }
        let subPt = GlobalFontMagnification.scaledSize(9.5 * fontScale, percent: magnificationPercent)
        let row2 = ceil(subPt * 1.32)
        return ceil(6 + row1 + 2 + row2 + 6)
    }

    func configure(
        item: SidebarWorkspaceSnapshotBuilder.PanelItem,
        isWorkspaceActive: Bool,
        model: SidebarWorkspaceRowModel,
        palette: SidebarRowPalette,
        onSelect: @escaping () -> Void
    ) {
        self.onSelect = onSelect
        self.isSelectedCard = isWorkspaceActive && item.isFocused
        self.isDarkScheme = model.colorSchemeIsDark
        self.accentColor = palette.accentColor
        let subtitle = item.subtitle ?? ""
        self.preferredHeight = Self.cardHeight(
            hasSubtitle: !subtitle.isEmpty,
            fontScale: model.fontScale,
            magnificationPercent: model.globalFontMagnificationPercent
        )
        self.toolTip = item.tooltip

        let primaryColor: NSColor = isDarkScheme
            ? NSColor.white.withAlphaComponent(isSelectedCard ? 0.96 : 0.84)
            : NSColor.labelColor.withAlphaComponent(isSelectedCard ? 0.95 : 0.82)
        let secondaryColor: NSColor = isDarkScheme
            ? NSColor.white.withAlphaComponent(0.54)
            : NSColor.secondaryLabelColor.withAlphaComponent(0.85)

        titleField.stringValue = item.title
        titleField.font = .monospacedSystemFont(
            ofSize: model.scaled(11.5),
            weight: isSelectedCard ? .medium : .regular
        )
        titleField.textColor = primaryColor

        iconView.image = RenderableSystemSymbol.configuredAppKitImage(
            systemName: item.iconName,
            pointSize: model.scaled(10.5),
            weight: .regular
        )
        iconView.contentTintColor = secondaryColor

        subtitleField.stringValue = subtitle
        subtitleField.isHidden = subtitle.isEmpty
        subtitleField.font = .monospacedSystemFont(ofSize: model.scaled(9.5), weight: .regular)
        subtitleField.textColor = secondaryColor

        updateVisualChrome()
        needsLayout = true
    }

    func resetForReuse() {
        isHovered = false
        onSelect = nil
        toolTip = nil
    }

    private func updateVisualChrome() {
        if isSelectedCard {
            backgroundLayerView.layer?.backgroundColor = (
                isDarkScheme
                    ? NSColor.white.withAlphaComponent(0.11)
                    : NSColor.black.withAlphaComponent(0.065)
            ).cgColor
            backgroundLayerView.layer?.borderWidth = 0.5
            backgroundLayerView.layer?.borderColor = (
                isDarkScheme
                    ? NSColor.white.withAlphaComponent(0.12)
                    : NSColor.black.withAlphaComponent(0.07)
            ).cgColor
        } else if isHovered {
            backgroundLayerView.layer?.backgroundColor = (
                isDarkScheme
                    ? NSColor.white.withAlphaComponent(0.06)
                    : NSColor.black.withAlphaComponent(0.04)
            ).cgColor
            backgroundLayerView.layer?.borderWidth = 0
        } else {
            backgroundLayerView.layer?.backgroundColor = NSColor.clear.cgColor
            backgroundLayerView.layer?.borderWidth = 0
        }

        let dotColor: NSColor = isSelectedCard
            ? accentColor.withAlphaComponent(0.92)
            : (isDarkScheme ? NSColor.white.withAlphaComponent(0.28) : NSColor.black.withAlphaComponent(0.22))
        statusDotView.layer?.backgroundColor = dotColor.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateVisualChrome()
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateVisualChrome()
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        // Consume clicks on the panel card so the parent NSTableView does not
        // start a workspace drag or swallow the panel focus action.
        guard event.buttonNumber == 0 else {
            super.mouseDown(with: event)
            return
        }
        onSelect?()
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        backgroundLayerView.frame = bounds

        let horizontalPad: CGFloat = 8
        let topPad: CGFloat = 6
        let dotSize: CGFloat = 6
        let iconSize: CGFloat = 13

        let titleHeight = ceil(titleField.fittingSize.height)
        let row1CenterY = topPad + titleHeight / 2

        var x = horizontalPad
        statusDotView.frame = NSRect(
            x: x,
            y: row1CenterY - dotSize / 2,
            width: dotSize,
            height: dotSize
        )
        statusDotView.layer?.cornerRadius = dotSize / 2
        x += dotSize + 7

        iconView.frame = NSRect(
            x: x,
            y: row1CenterY - iconSize / 2,
            width: iconSize,
            height: iconSize
        )
        x += iconSize + 5

        let titleX = x
        let titleWidth = max(10, width - horizontalPad - titleX)
        titleField.frame = NSRect(x: titleX, y: topPad, width: titleWidth, height: titleHeight)

        if !subtitleField.isHidden {
            let subX = horizontalPad + dotSize + 7
            let subWidth = max(10, width - horizontalPad - subX)
            let subHeight = ceil(subtitleField.fittingSize.height)
            subtitleField.frame = NSRect(
                x: subX,
                y: topPad + titleHeight + 2,
                width: subWidth,
                height: subHeight
            )
        }
    }
}
