import AppKit

extension NSTextView {
    /// Applies the File Preview tab-stop width to existing paragraphs and the
    /// typing attributes used for newly inserted tabs.
    func applyFilePreviewTabWidth(_ tabWidth: Int) {
        let columns = max(1, tabWidth)
        let font = font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let spaceWidth: CGFloat = {
            var uniChar: UniChar = 0x0020
            var glyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(font as CTFont, &uniChar, &glyph, 1) {
                var advance = CGSize.zero
                CTFontGetAdvancesForGlyphs(font as CTFont, .horizontal, &glyph, &advance, 1)
                if advance.width.isFinite, advance.width > 0.5 {
                    return advance.width
                }
            }
            return ("        " as NSString).size(withAttributes: [.font: font]).width / 8.0
        }()
        guard spaceWidth.isFinite, spaceWidth > 0 else { return }
        let interval = spaceWidth * CGFloat(columns)
        if let savingTextView = self as? SavingTextView,
           savingTextView.appliedFilePreviewTabWidth == columns,
           let previousInterval = savingTextView.appliedFilePreviewTabStopInterval,
           abs(previousInterval - interval) < 0.01 {
            return
        }

        let paragraphStyle = NSMutableParagraphStyle()
        if let defaultParagraphStyle {
            paragraphStyle.setParagraphStyle(defaultParagraphStyle)
        }
        paragraphStyle.defaultTabInterval = interval
        // Add subtle inter-line breathing room below each line without distorting
        // caret height or pushing text below the line-number gutter baseline.
        paragraphStyle.lineSpacing = 2.0
        // Explicit stops override `defaultTabInterval`; clear them so the
        // editor and indent-guide overlay share one tab geometry.
        paragraphStyle.tabStops = []
        defaultParagraphStyle = paragraphStyle
        typingAttributes[.paragraphStyle] = paragraphStyle

        if let storage = textStorage, storage.length > 0 {
            storage.addAttribute(
                .paragraphStyle,
                value: paragraphStyle,
                range: NSRange(location: 0, length: storage.length)
            )
        }
        if let savingTextView = self as? SavingTextView {
            savingTextView.appliedFilePreviewTabWidth = columns
            savingTextView.appliedFilePreviewTabStopInterval = interval
        }
    }
}
