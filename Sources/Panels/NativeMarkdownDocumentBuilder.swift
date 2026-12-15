import AppKit
import cmark_gfm
import cmark_gfm_extensions
import CmuxSyntaxHighlighting
import Foundation

struct NativeMarkdownHeading: Identifiable, Equatable, Sendable {
    let id: String
    let level: Int
    let title: String
    let slug: String
    let utf16Location: Int
}

struct NativeMarkdownCodeBlock: Identifiable, Equatable, Sendable {
    let id: Int
    let language: String
    let code: String
    let utf16Range: NSRange
}

struct NativeMarkdownImageRequest: Sendable {
    let id: Int
    let source: String
    let altText: String
    let utf16Location: Int
    let maxDisplayWidth: CGFloat?
    let maxDisplayHeight: CGFloat?
}

struct NativeMarkdownRenderResult {
    let attributedString: NSAttributedString
    let headings: [NativeMarkdownHeading]
    let codeBlocks: [NativeMarkdownCodeBlock]
    let imageRequests: [NativeMarkdownImageRequest]
    let imageAttachments: [Int: NSTextAttachment]
}

extension NSAttributedString.Key {
    static let cmuxMarkdownCodeBlock = NSAttributedString.Key("cmux.markdown.codeBlock")
    static let cmuxMarkdownInlineCode = NSAttributedString.Key("cmux.markdown.inlineCode")
    static let cmuxMarkdownKbd = NSAttributedString.Key("cmux.markdown.kbd")
    static let cmuxMarkdownMark = NSAttributedString.Key("cmux.markdown.mark")
    static let cmuxMarkdownBlockquoteDepth = NSAttributedString.Key("cmux.markdown.blockquoteDepth")
    static let cmuxMarkdownHorizontalRule = NSAttributedString.Key("cmux.markdown.horizontalRule")
    static let cmuxMarkdownHeadingUnderline = NSAttributedString.Key("cmux.markdown.headingUnderline")
    static let cmuxMarkdownMathBlock = NSAttributedString.Key("cmux.markdown.mathBlock")
}

struct NativeMarkdownTheme: Equatable, Sendable {
    let isDark: Bool
    let baseFontSize: CGFloat
    let codeFontFamily: String

    init(isDark: Bool, baseFontSize: CGFloat, codeFontFamily: String = "") {
        self.isDark = isDark
        self.baseFontSize = baseFontSize
        self.codeFontFamily = codeFontFamily
    }

    func codeFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let trimmed = codeFontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let base = NSFontDescriptor(fontAttributes: [.family: trimmed])
            let desc = weight != .regular
                ? base.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: weight]])
                : base
            if let resolved = NSFont(descriptor: desc, size: size) {
                return resolved
            }
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    var textColor: NSColor { isDark ? NSColor(white: 0.90, alpha: 1) : NSColor(white: 0.13, alpha: 1) }
    var secondaryTextColor: NSColor { isDark ? NSColor(white: 0.62, alpha: 1) : NSColor(white: 0.42, alpha: 1) }
    var linkColor: NSColor { isDark ? NSColor(red: 0.38, green: 0.68, blue: 1.0, alpha: 1) : NSColor(red: 0.04, green: 0.41, blue: 0.85, alpha: 1) }
    var inlineCodeBackground: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.09) : NSColor(white: 0.0, alpha: 0.06) }
    var inlineCodeForeground: NSColor { isDark ? NSColor(red: 0.95, green: 0.64, blue: 0.56, alpha: 1) : NSColor(red: 0.72, green: 0.15, blue: 0.25, alpha: 1) }
    var kbdBackground: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.10) : NSColor(white: 0.96, alpha: 1) }
    var kbdBorder: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.24) : NSColor(white: 0.0, alpha: 0.20) }
    var markBackground: NSColor { isDark ? NSColor(red: 0.95, green: 0.78, blue: 0.15, alpha: 0.28) : NSColor(red: 1.0, green: 0.91, blue: 0.35, alpha: 0.55) }
    var codeBlockBackground: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.055) : NSColor(white: 0.0, alpha: 0.035) }
    var codeBlockBorder: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.11) : NSColor(white: 0.0, alpha: 0.09) }
    var blockquoteBarColor: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.24) : NSColor(white: 0.0, alpha: 0.20) }
    var ruleColor: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.14) : NSColor(white: 0.0, alpha: 0.12) }
    var tableHeaderBackground: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.07) : NSColor(white: 0.0, alpha: 0.045) }
    var tableAltRowBackground: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.025) : NSColor(white: 0.0, alpha: 0.02) }
    var tableBorderColor: NSColor { isDark ? NSColor(white: 1.0, alpha: 0.14) : NSColor(white: 0.0, alpha: 0.13) }
    var mathBlockBackground: NSColor { isDark ? NSColor(red: 0.35, green: 0.55, blue: 0.95, alpha: 0.07) : NSColor(red: 0.10, green: 0.40, blue: 0.85, alpha: 0.045) }
}

/// Pure-native cmark-gfm Markdown AST -> NSAttributedString builder.
/// Runs off the main thread; zero WebKit, zero disk access.
final class NativeMarkdownDocumentBuilder {
    private static let extensionRegistration: Void = {
        cmark_gfm_core_extensions_ensure_registered()
    }()

    fileprivate static func highlightCode(_ code: String, language: String, theme: NativeMarkdownTheme, fontSize: CGFloat) -> NSAttributedString? {
        guard !code.isEmpty, code.utf8.count <= 256 * 1024 else { return nil }
        let tokenTheme: TokenTheme = theme.isDark ? .dark : .light
        guard let raw = TreeSitterSyntaxEngine.highlightSync(
            text: code,
            language: language.isEmpty ? nil : language,
            theme: tokenTheme
        ) else {
            return nil
        }
        let mutable = NSMutableAttributedString(attributedString: raw)
        let font = theme.codeFont(size: fontSize, weight: .regular)
        mutable.addAttribute(.font, value: font, range: NSRange(location: 0, length: mutable.length))
        return mutable
    }

    static func build(markdown: String, theme: NativeMarkdownTheme) -> NativeMarkdownRenderResult {
        _ = extensionRegistration
        let preprocessed = preprocessBlockMath(markdown)

        let options = CMARK_OPT_DEFAULT | CMARK_OPT_SMART | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE
        guard let parser = cmark_parser_new(options) else {
            return NativeMarkdownRenderResult(
                attributedString: NSAttributedString(string: markdown),
                headings: [],
                codeBlocks: [],
                imageRequests: [],
                imageAttachments: [:]
            )
        }
        defer { cmark_parser_free(parser) }

        for extName in ["table", "strikethrough", "autolink", "tasklist"] {
            if let ext = cmark_find_syntax_extension(extName) {
                cmark_parser_attach_syntax_extension(parser, ext)
            }
        }

        let utf8 = Array(preprocessed.utf8)
        utf8.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                base.withMemoryRebound(to: CChar.self, capacity: buf.count) { chars in
                    cmark_parser_feed(parser, chars, buf.count)
                }
            }
        }

        guard let root = cmark_parser_finish(parser) else {
            return NativeMarkdownRenderResult(
                attributedString: NSAttributedString(string: markdown),
                headings: [],
                codeBlocks: [],
                imageRequests: [],
                imageAttachments: [:]
            )
        }
        defer { cmark_node_free(root) }

        let walker = ASTWalker(theme: theme)
        walker.renderChildren(of: root, context: .default)
        walker.trimTrailingNewlines()

        return NativeMarkdownRenderResult(
            attributedString: walker.output,
            headings: walker.headings,
            codeBlocks: walker.codeBlocks,
            imageRequests: walker.imageRequests,
            imageAttachments: walker.imageAttachments
        )
    }

    /// Converts fenced `$$ ... $$` display math blocks into fenced `cmux-math` code blocks
    /// so cmark-gfm preserves them verbatim without mangling `_` or `*` into emphasis.
    private static func preprocessBlockMath(_ source: String) -> String {
        guard source.contains("$$") else { return source }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [String] = []
        result.reserveCapacity(lines.count)
        var inFence = false
        var inMath = false
        var mathLines: [String] = []

        for rawLine in lines {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inMath, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                result.append(line)
                continue
            }
            if inFence {
                result.append(line)
                continue
            }
            if !inMath, trimmed.hasPrefix("$$") {
                if trimmed.count > 4, trimmed.hasSuffix("$$") {
                    let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                    result.append("```cmux-math")
                    result.append(inner)
                    result.append("```")
                } else {
                    inMath = true
                    mathLines.removeAll(keepingCapacity: true)
                    let remainder = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if !remainder.isEmpty { mathLines.append(remainder) }
                }
                continue
            }
            if inMath {
                if trimmed.hasSuffix("$$") {
                    let prefix = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespaces)
                    if !prefix.isEmpty { mathLines.append(prefix) }
                    result.append("```cmux-math")
                    result.append(contentsOf: mathLines)
                    result.append("```")
                    inMath = false
                    mathLines.removeAll(keepingCapacity: true)
                } else {
                    mathLines.append(line)
                }
                continue
            }
            result.append(line)
        }
        if inMath {
            result.append("$$")
            result.append(contentsOf: mathLines)
        }
        return result.joined(separator: "\n")
    }
}

// MARK: - AST Walker

private final class ASTWalker {
    struct InlineStyle {
        var isBold = false
        var isItalic = false
        var isUnderline = false
        var isStrikethrough = false
        var isInlineCode = false
        var isKbd = false
        var isMark = false
        var baselineOffset: CGFloat = 0
        var linkURL: URL?
        var fontSize: CGFloat
        var textColor: NSColor
        var blockquoteDepth: Int = 0
        var listIndent: CGFloat = 0

        static func base(theme: NativeMarkdownTheme) -> InlineStyle {
            InlineStyle(fontSize: theme.baseFontSize, textColor: theme.textColor)
        }
    }

    struct BlockContext {
        var blockquoteDepth: Int = 0
        var listDepth: Int = 0
        var tightList: Bool = false
        var alignment: NSTextAlignment? = nil
        static let `default` = BlockContext()
    }

    let theme: NativeMarkdownTheme
    let output = NSMutableAttributedString()
    var headings: [NativeMarkdownHeading] = []
    var codeBlocks: [NativeMarkdownCodeBlock] = []
    var imageRequests: [NativeMarkdownImageRequest] = []
    var imageAttachments: [Int: NSTextAttachment] = [:]

    private var slugCounts: [String: Int] = [:]
    private var nextCodeBlockID = 0
    private var nextImageID = 0
    private var blockAlignmentStack: [NSTextAlignment] = []
    private var inlineHTMLStack: [InlineStyle] = []

    init(theme: NativeMarkdownTheme) {
        self.theme = theme
    }

    func trimTrailingNewlines() {
        while output.length > 0 {
            let lastChar = (output.string as NSString).character(at: output.length - 1)
            if lastChar == 0x0A { // \n
                output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
            } else {
                break
            }
        }
    }

    func renderChildren(of node: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        var child = cmark_node_first_child(node)
        while let current = child {
            renderBlock(current, context: context)
            child = cmark_node_next(current)
        }
    }

    private func renderBlock(_ node: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        let nodeType = cmark_node_get_type(node)
        let typeString = cmark_node_get_type_string(node).map { String(cString: $0) } ?? ""

        if typeString == "table" {
            renderTable(node, context: context)
            return
        }

        switch nodeType {
        case CMARK_NODE_HEADING:
            renderHeading(node, context: context)
        case CMARK_NODE_PARAGRAPH:
            renderParagraph(node, context: context)
        case CMARK_NODE_BLOCK_QUOTE:
            var childCtx = context
            childCtx.blockquoteDepth += 1
            renderChildren(of: node, context: childCtx)
        case CMARK_NODE_LIST:
            renderList(node, context: context)
        case CMARK_NODE_CODE_BLOCK:
            renderCodeBlock(node, context: context)
        case CMARK_NODE_THEMATIC_BREAK:
            renderHorizontalRule(context: context)
        case CMARK_NODE_HTML_BLOCK:
            if let literal = cmark_node_get_literal(node) {
                let raw = String(cString: literal)
                renderHTMLBlock(raw, context: context)
            }
        default:
            renderChildren(of: node, context: context)
        }
    }

    private func renderHeading(_ node: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        let level = max(1, min(6, Int(cmark_node_get_heading_level(node))))
        let sizeScale: [CGFloat] = [1.80, 1.48, 1.24, 1.08, 1.00, 0.92]
        let fontSize = round(theme.baseFontSize * sizeScale[level - 1])
        let startLocation = output.length

        let paragraphStyle = makeParagraphStyle(
            context: context,
            spacingBefore: level <= 2 ? 18 : 14,
            spacingAfter: level <= 2 ? 10 : 6,
            lineHeightMultiple: 1.28
        )

        var inline = InlineStyle(
            isBold: true,
            fontSize: fontSize,
            textColor: level == 6 ? theme.secondaryTextColor : theme.textColor,
            blockquoteDepth: context.blockquoteDepth,
            listIndent: listIndent(for: context)
        )
        let titleStart = output.length
        renderInlines(of: node, style: &inline, paragraphStyle: paragraphStyle)
        let titleText = (output.string as NSString)
            .substring(with: NSRange(location: titleStart, length: output.length - titleStart))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let trailingAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: inline.textColor,
            .paragraphStyle: paragraphStyle,
        ]
        output.append(NSAttributedString(string: "\n", attributes: trailingAttrs))

        if level <= 2, output.length > startLocation {
            output.addAttribute(
                .cmuxMarkdownHeadingUnderline,
                value: true,
                range: NSRange(location: startLocation, length: output.length - startLocation)
            )
        }

        if !titleText.isEmpty {
            let baseSlug = Self.slugify(titleText)
            let count = slugCounts[baseSlug, default: 0]
            slugCounts[baseSlug] = count + 1
            let uniqueSlug = count == 0 ? baseSlug : "\(baseSlug)-\(count)"
            headings.append(NativeMarkdownHeading(
                id: "\(startLocation)-\(uniqueSlug)",
                level: level,
                title: titleText,
                slug: uniqueSlug,
                utf16Location: startLocation
            ))
        }
    }

    private func renderParagraph(_ node: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        let paragraphStyle = makeParagraphStyle(
            context: context,
            spacingBefore: context.tightList ? 1 : 2,
            spacingAfter: context.tightList ? 3 : 10,
            lineHeightMultiple: 1.52
        )
        var inline = InlineStyle(
            fontSize: theme.baseFontSize,
            textColor: context.blockquoteDepth > 0 ? theme.secondaryTextColor : theme.textColor,
            blockquoteDepth: context.blockquoteDepth,
            listIndent: listIndent(for: context)
        )
        let start = output.length
        renderInlines(of: node, style: &inline, paragraphStyle: paragraphStyle)
        output.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: theme.baseFontSize),
            .paragraphStyle: paragraphStyle,
        ]))
        if context.blockquoteDepth > 0, output.length > start {
            output.addAttribute(
                .cmuxMarkdownBlockquoteDepth,
                value: context.blockquoteDepth,
                range: NSRange(location: start, length: output.length - start)
            )
        }
    }

    private func renderList(_ node: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        let listType = cmark_node_get_list_type(node)
        let isOrdered = listType == CMARK_ORDERED_LIST
        let isTight = cmark_node_get_list_tight(node) != 0
        var index = Int(cmark_node_get_list_start(node))

        var item = cmark_node_first_child(node)
        while let currentItem = item {
            var itemCtx = context
            itemCtx.listDepth += 1
            itemCtx.tightList = isTight

            let marker: String
            let isTask = (cmark_node_get_type_string(currentItem).map { String(cString: $0) } == "tasklist")
                || cmark_gfm_extensions_get_tasklist_item_checked(currentItem)
            let taskState = Self.taskListState(for: currentItem)
            if let checked = taskState {
                marker = checked ? "☑ " : "☐ "
            } else if isOrdered {
                marker = "\(index). "
                index += 1
            } else {
                let bullets = ["• ", "◦ ", "▪ "]
                marker = bullets[(itemCtx.listDepth - 1) % bullets.count]
            }
            _ = isTask

            renderListItem(currentItem, marker: marker, isCheckedTask: taskState == true, context: itemCtx)
            item = cmark_node_next(currentItem)
        }

        if context.listDepth == 0 {
            let spacerStyle = NSMutableParagraphStyle()
            spacerStyle.minimumLineHeight = 4
            spacerStyle.maximumLineHeight = 4
            output.append(NSAttributedString(string: "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 4),
                .paragraphStyle: spacerStyle,
            ]))
        }
    }

    private static func taskListState(for itemNode: UnsafeMutablePointer<cmark_node>) -> Bool? {
        guard let typeStr = cmark_node_get_type_string(itemNode) else { return nil }
        if String(cString: typeStr) == "tasklist" {
            return cmark_gfm_extensions_get_tasklist_item_checked(itemNode)
        }
        return nil
    }

    private func renderListItem(
        _ itemNode: UnsafeMutablePointer<cmark_node>,
        marker: String,
        isCheckedTask: Bool,
        context: BlockContext
    ) {
        var child = cmark_node_first_child(itemNode)
        var didEmitMarker = false
        let indent = listIndent(for: context)

        while let current = child {
            if !didEmitMarker, cmark_node_get_type(current) == CMARK_NODE_PARAGRAPH {
                didEmitMarker = true
                let paragraphStyle = makeParagraphStyle(
                    context: context,
                    spacingBefore: 1,
                    spacingAfter: context.tightList ? 3 : 6,
                    lineHeightMultiple: 1.50
                )
                paragraphStyle.firstLineHeadIndent = max(0, indent - 18)
                paragraphStyle.headIndent = indent

                let markerColor: NSColor = isCheckedTask ? theme.linkColor : theme.secondaryTextColor
                let markerAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: theme.baseFontSize, weight: .medium),
                    .foregroundColor: markerColor,
                    .paragraphStyle: paragraphStyle,
                ]
                let start = output.length
                output.append(NSAttributedString(string: marker, attributes: markerAttrs))

                var inline = InlineStyle(
                    fontSize: theme.baseFontSize,
                    textColor: context.blockquoteDepth > 0 ? theme.secondaryTextColor : theme.textColor,
                    blockquoteDepth: context.blockquoteDepth,
                    listIndent: indent
                )
                renderInlines(of: current, style: &inline, paragraphStyle: paragraphStyle)
                output.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: theme.baseFontSize),
                    .paragraphStyle: paragraphStyle,
                ]))
                if context.blockquoteDepth > 0, output.length > start {
                    output.addAttribute(
                        .cmuxMarkdownBlockquoteDepth,
                        value: context.blockquoteDepth,
                        range: NSRange(location: start, length: output.length - start)
                    )
                }
            } else {
                renderBlock(current, context: context)
            }
            child = cmark_node_next(current)
        }
    }

    private func renderCodeBlock(_ node: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        let info = cmark_node_get_fence_info(node).map { String(cString: $0) } ?? ""
        let language = info.split(separator: " ").first.map(String.init) ?? ""
        let rawCode = cmark_node_get_literal(node).map { String(cString: $0) } ?? ""
        let trimmedCode = rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode

        if language == "cmux-math" {
            renderMathBlock(trimmedCode, context: context)
            return
        }

        let codeFontSize = max(10, theme.baseFontSize - 0.5)
        let codeFont = theme.codeFont(size: codeFontSize, weight: .regular)
        let codeParagraph = NSMutableParagraphStyle()
        let baseIndent = listIndent(for: context) + CGFloat(context.blockquoteDepth) * 16
        codeParagraph.firstLineHeadIndent = baseIndent + 14
        codeParagraph.headIndent = baseIndent + 14
        codeParagraph.tailIndent = -14
        codeParagraph.lineHeightMultiple = 1.38
        codeParagraph.paragraphSpacing = 0
        codeParagraph.paragraphSpacingBefore = 0

        let blockID = nextCodeBlockID
        nextCodeBlockID += 1
        let start = output.length

        // Top language header line inside code card (subtle label)
        if !language.isEmpty {
            let langStyle = NSMutableParagraphStyle()
            langStyle.firstLineHeadIndent = baseIndent + 14
            langStyle.headIndent = baseIndent + 14
            langStyle.paragraphSpacingBefore = 8
            langStyle.paragraphSpacing = 4
            output.append(NSAttributedString(string: language + "\n", attributes: [
                .font: theme.codeFont(size: max(10, codeFontSize - 1.5), weight: .medium),
                .foregroundColor: theme.secondaryTextColor,
                .paragraphStyle: langStyle,
                .cmuxMarkdownCodeBlock: blockID,
            ]))
        }

        let highlighted: NSAttributedString
        if let colored = NativeMarkdownDocumentBuilder.highlightCode(
            trimmedCode,
            language: language,
            theme: theme,
            fontSize: codeFontSize
        ) {
            let mutable = NSMutableAttributedString(attributedString: colored)
            let fullRange = NSRange(location: 0, length: mutable.length)
            mutable.addAttribute(.paragraphStyle, value: codeParagraph, range: fullRange)
            mutable.addAttribute(.cmuxMarkdownCodeBlock, value: blockID, range: fullRange)
            // Remove any backgroundColor emitted by Highlightr so our card background draws cleanly.
            mutable.removeAttribute(.backgroundColor, range: fullRange)
            highlighted = mutable
        } else {
            highlighted = NSAttributedString(string: trimmedCode, attributes: [
                .font: codeFont,
                .foregroundColor: theme.textColor,
                .paragraphStyle: codeParagraph,
                .cmuxMarkdownCodeBlock: blockID,
            ])
        }

        output.append(highlighted)
        output.append(NSAttributedString(string: "\n", attributes: [
            .font: codeFont,
            .paragraphStyle: codeParagraph,
            .cmuxMarkdownCodeBlock: blockID,
        ]))

        let codeRange = NSRange(location: start, length: output.length - start)
        codeBlocks.append(NativeMarkdownCodeBlock(
            id: blockID,
            language: language,
            code: trimmedCode,
            utf16Range: codeRange
        ))

        // Breathing room after code card
        let spacer = NSMutableParagraphStyle()
        spacer.minimumLineHeight = 10
        spacer.maximumLineHeight = 10
        output.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 6),
            .paragraphStyle: spacer,
        ]))
    }

    private func renderMathBlock(_ latex: String, context: BlockContext) {
        let formatted = Self.formatLatexMath(latex)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.paragraphSpacingBefore = 10
        style.paragraphSpacing = 12
        style.lineHeightMultiple = 1.45
        let mathFont = NSFont(name: "Georgia-Italic", size: theme.baseFontSize + 2)
            ?? NSFont.systemFont(ofSize: theme.baseFontSize + 2)

        output.append(NSAttributedString(string: formatted + "\n", attributes: [
            .font: mathFont,
            .foregroundColor: theme.textColor,
            .paragraphStyle: style,
            .cmuxMarkdownMathBlock: true,
        ]))
    }

    private func renderHorizontalRule(context: BlockContext) {
        let style = makeParagraphStyle(context: context, spacingBefore: 12, spacingAfter: 12, lineHeightMultiple: 1.0)
        output.append(NSAttributedString(string: "\u{200B}\n", attributes: [
            .font: NSFont.systemFont(ofSize: 8),
            .paragraphStyle: style,
            .cmuxMarkdownHorizontalRule: true,
        ]))
    }

    private func renderTable(_ tableNode: UnsafeMutablePointer<cmark_node>, context: BlockContext) {
        let columnCount = Int(cmark_gfm_extensions_get_table_columns(tableNode))
        guard columnCount > 0 else { return }

        let alignmentsPtr = cmark_gfm_extensions_get_table_alignments(tableNode)
        var alignments: [NSTextAlignment] = []
        for col in 0..<columnCount {
            let code = alignmentsPtr?[col] ?? 0
            switch UnicodeScalar(code) {
            case "c": alignments.append(.center)
            case "r": alignments.append(.right)
            default: alignments.append(.left)
            }
        }

        let textTable = NSTextTable()
        textTable.numberOfColumns = columnCount
        textTable.collapsesBorders = true
        textTable.hidesEmptyCells = false
        textTable.setContentWidth(100, type: .percentageValueType)

        var rowIndex = 0
        var rowNode = cmark_node_first_child(tableNode)
        while let currentRow = rowNode {
            let isHeader = cmark_gfm_extensions_get_table_row_is_header(currentRow) != 0
            var colIndex = 0
            var cellNode = cmark_node_first_child(currentRow)

            while let currentCell = cellNode, colIndex < columnCount {
                let block = NSTextTableBlock(
                    table: textTable,
                    startingRow: rowIndex,
                    rowSpan: 1,
                    startingColumn: colIndex,
                    columnSpan: 1
                )
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setBorderColor(theme.tableBorderColor)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)

                if isHeader {
                    block.backgroundColor = theme.tableHeaderBackground
                } else if rowIndex % 2 == 0 {
                    block.backgroundColor = theme.tableAltRowBackground
                }

                let cellStyle = NSMutableParagraphStyle()
                cellStyle.textBlocks = [block]
                cellStyle.alignment = alignments[colIndex]
                cellStyle.lineHeightMultiple = 1.38

                var inline = InlineStyle(
                    isBold: isHeader,
                    fontSize: theme.baseFontSize - 0.5,
                    textColor: theme.textColor
                )
                let beforeLen = output.length
                renderInlines(of: currentCell, style: &inline, paragraphStyle: cellStyle)
                if output.length == beforeLen {
                    output.append(NSAttributedString(string: " ", attributes: [
                        .font: NSFont.systemFont(ofSize: theme.baseFontSize - 0.5),
                        .paragraphStyle: cellStyle,
                    ]))
                }
                output.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: theme.baseFontSize - 0.5),
                    .paragraphStyle: cellStyle,
                ]))

                colIndex += 1
                cellNode = cmark_node_next(currentCell)
            }

            rowIndex += 1
            rowNode = cmark_node_next(currentRow)
        }

        let spacer = NSMutableParagraphStyle()
        spacer.minimumLineHeight = 10
        spacer.maximumLineHeight = 10
        output.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 6),
            .paragraphStyle: spacer,
        ]))
    }

    // MARK: - Inline Rendering

    private func renderInlines(
        of node: UnsafeMutablePointer<cmark_node>,
        style: inout InlineStyle,
        paragraphStyle: NSParagraphStyle
    ) {
        let savedDepth = inlineHTMLStack.count
        var child = cmark_node_first_child(node)
        while let current = child {
            renderInline(current, style: &style, paragraphStyle: paragraphStyle)
            child = cmark_node_next(current)
        }
        if inlineHTMLStack.count > savedDepth {
            inlineHTMLStack.removeSubrange(savedDepth...)
        }
    }

    private func renderInline(
        _ node: UnsafeMutablePointer<cmark_node>,
        style: inout InlineStyle,
        paragraphStyle: NSParagraphStyle
    ) {
        let nodeType = cmark_node_get_type(node)
        let typeString = cmark_node_get_type_string(node).map { String(cString: $0) } ?? ""

        if typeString == "strikethrough" {
            var nested = style
            nested.isStrikethrough = true
            renderInlines(of: node, style: &nested, paragraphStyle: paragraphStyle)
            return
        }

        switch nodeType {
        case CMARK_NODE_TEXT:
            if let literal = cmark_node_get_literal(node) {
                let text = String(cString: literal)
                appendTextWithInlineMath(text, style: style, paragraphStyle: paragraphStyle)
            }
        case CMARK_NODE_SOFTBREAK:
            output.append(NSAttributedString(string: " ", attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
        case CMARK_NODE_LINEBREAK:
            output.append(NSAttributedString(string: "\u{2028}", attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
        case CMARK_NODE_STRONG:
            var nested = style
            nested.isBold = true
            renderInlines(of: node, style: &nested, paragraphStyle: paragraphStyle)
        case CMARK_NODE_EMPH:
            var nested = style
            nested.isItalic = true
            renderInlines(of: node, style: &nested, paragraphStyle: paragraphStyle)
        case CMARK_NODE_CODE:
            if let literal = cmark_node_get_literal(node) {
                let code = String(cString: literal)
                let codeFont = theme.codeFont(size: max(10, style.fontSize - 0.5), weight: .regular)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: codeFont,
                    .foregroundColor: style.linkURL != nil ? theme.linkColor : theme.inlineCodeForeground,
                    .paragraphStyle: paragraphStyle,
                    .cmuxMarkdownInlineCode: true,
                ]
                if let link = style.linkURL {
                    attrs[.link] = link
                }
                output.append(NSAttributedString(string: " \(code) ", attributes: attrs))
            }
        case CMARK_NODE_LINK:
            var nested = style
            if let urlPtr = cmark_node_get_url(node) {
                let rawURL = String(cString: urlPtr)
                nested.linkURL = URL(string: rawURL)
                    ?? rawURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
            }
            nested.textColor = theme.linkColor
            renderInlines(of: node, style: &nested, paragraphStyle: paragraphStyle)
        case CMARK_NODE_IMAGE:
            renderImage(node, paragraphStyle: paragraphStyle)
        case CMARK_NODE_HTML_INLINE:
            if let literal = cmark_node_get_literal(node) {
                let html = String(cString: literal)
                handleInlineHTML(html, style: &style, paragraphStyle: paragraphStyle)
            }
        default:
            renderInlines(of: node, style: &style, paragraphStyle: paragraphStyle)
        }
    }

    private func renderImage(
        _ node: UnsafeMutablePointer<cmark_node>,
        paragraphStyle: NSParagraphStyle
    ) {
        let src = cmark_node_get_url(node).map { String(cString: $0) } ?? ""
        var altParts: [String] = []
        var child = cmark_node_first_child(node)
        while let current = child {
            if let lit = cmark_node_get_literal(current) {
                altParts.append(String(cString: lit))
            }
            child = cmark_node_next(current)
        }
        let altText = altParts.joined()
        appendImage(
            source: src,
            altText: altText,
            maxDisplayWidth: nil,
            maxDisplayHeight: nil,
            linkURL: nil,
            paragraphStyle: paragraphStyle
        )
    }

    private func appendImage(
        source src: String,
        altText: String,
        maxDisplayWidth: CGFloat?,
        maxDisplayHeight: CGFloat?,
        linkURL: URL?,
        paragraphStyle: NSParagraphStyle
    ) {
        guard !src.isEmpty else { return }

        let imageID = nextImageID
        nextImageID += 1
        let location = output.length

        let attachment = NSTextAttachment()
        attachment.image = Self.makePlaceholderImage(
            altText: altText.isEmpty ? (src as NSString).lastPathComponent : altText,
            isDark: theme.isDark
        )
        let attachStr = NSMutableAttributedString(attachment: attachment)
        let fullRange = NSRange(location: 0, length: attachStr.length)
        attachStr.addAttribute(.paragraphStyle, value: paragraphStyle, range: fullRange)
        if let linkURL {
            attachStr.addAttribute(.link, value: linkURL, range: fullRange)
        }
        output.append(attachStr)

        imageAttachments[imageID] = attachment
        imageRequests.append(NativeMarkdownImageRequest(
            id: imageID,
            source: src,
            altText: altText,
            utf16Location: location,
            maxDisplayWidth: maxDisplayWidth,
            maxDisplayHeight: maxDisplayHeight
        ))
    }

    private static func makePlaceholderImage(altText: String, isDark: Bool) -> NSImage {
        let label = "  \(altText)  "
        let font = NSFont.systemFont(ofSize: 11.5)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: isDark ? NSColor(white: 0.65, alpha: 1) : NSColor(white: 0.45, alpha: 1),
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let size = NSSize(width: max(80, min(360, textSize.width + 20)), height: 26)
        let img = NSImage(size: size)
        img.lockFocus()
        let rect = NSRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        (isDark ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.04)).setFill()
        path.fill()
        (isDark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.12)).setStroke()
        path.stroke()
        (label as NSString).draw(
            at: NSPoint(x: 10, y: (size.height - textSize.height) / 2),
            withAttributes: attrs
        )
        img.unlockFocus()
        return img
    }

    private func appendTextWithInlineMath(
        _ text: String,
        style: InlineStyle,
        paragraphStyle: NSParagraphStyle
    ) {
        guard text.contains("$") else {
            output.append(NSAttributedString(string: text, attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
            return
        }

        let nsText = text as NSString
        guard let regex = try? NSRegularExpression(pattern: #"(?<!\\)\$([^\$\n]+?)(?<!\\)\$"#) else {
            output.append(NSAttributedString(string: text, attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
            return
        }

        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else {
            output.append(NSAttributedString(string: text, attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
            return
        }

        var cursor = 0
        let baseAttrs = inlineAttributes(for: style, paragraphStyle: paragraphStyle)
        let mathFont = NSFont(name: "Georgia-Italic", size: style.fontSize + 0.5)
            ?? NSFont.systemFont(ofSize: style.fontSize)

        for match in matches {
            if match.range.location > cursor {
                let prefix = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                output.append(NSAttributedString(string: prefix, attributes: baseAttrs))
            }
            let inner = nsText.substring(with: match.range(at: 1))
            let formatted = Self.formatLatexMath(inner)
            var mathAttrs = baseAttrs
            mathAttrs[.font] = mathFont
            output.append(NSAttributedString(string: formatted, attributes: mathAttrs))
            cursor = match.range.location + match.range.length
        }

        if cursor < nsText.length {
            let suffix = nsText.substring(from: cursor)
            output.append(NSAttributedString(string: suffix, attributes: baseAttrs))
        }
    }

    // MARK: - Helpers

    private func listIndent(for context: BlockContext) -> CGFloat {
        CGFloat(context.listDepth) * 22
    }

    private func makeParagraphStyle(
        context: BlockContext,
        spacingBefore: CGFloat,
        spacingAfter: CGFloat,
        lineHeightMultiple: CGFloat = 1.5
    ) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        let indent = listIndent(for: context) + CGFloat(context.blockquoteDepth) * 16
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        style.lineHeightMultiple = lineHeightMultiple
        if let alignment = context.alignment ?? blockAlignmentStack.last {
            style.alignment = alignment
        }
        return style
    }

    private func inlineAttributes(
        for style: InlineStyle,
        paragraphStyle: NSParagraphStyle
    ) -> [NSAttributedString.Key: Any] {
        var font: NSFont
        if style.isInlineCode || style.isKbd {
            font = theme.codeFont(
                size: max(10, style.fontSize - 0.5),
                weight: style.isBold ? .semibold : .regular
            )
        } else {
            font = NSFont.systemFont(ofSize: style.fontSize, weight: style.isBold ? .semibold : .regular)
            if style.isItalic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
        }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: style.isInlineCode && style.linkURL == nil ? theme.inlineCodeForeground : style.textColor,
            .paragraphStyle: paragraphStyle,
        ]
        if style.isUnderline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.isStrikethrough {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.foregroundColor] = theme.secondaryTextColor
        }
        if style.isInlineCode {
            attrs[.cmuxMarkdownInlineCode] = true
        }
        if style.isKbd {
            attrs[.cmuxMarkdownKbd] = true
        }
        if style.isMark {
            attrs[.cmuxMarkdownMark] = true
        }
        if style.baselineOffset != 0 {
            attrs[.baselineOffset] = style.baselineOffset
        }
        if let link = style.linkURL {
            attrs[.link] = link
        }
        return attrs
    }

    private static func slugify(_ heading: String) -> String {
        let lowered = heading.lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "- "))
        let filtered = lowered.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(filtered))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
    }

    /// Lightweight native LaTeX -> Unicode math formatter (zero external dependencies).
    private static func formatLatexMath(_ raw: String) -> String {
        var s = raw
        // \frac{a}{b} -> (a)/(b)
        if let fracRegex = try? NSRegularExpression(pattern: #"\\frac\{([^{}]+)\}\{([^{}]+)\}"#) {
            for _ in 0..<4 {
                let ns = s as NSString
                let matches = fracRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
                if matches.isEmpty { break }
                var next = s
                for m in matches.reversed() {
                    let a = ns.substring(with: m.range(at: 1))
                    let b = ns.substring(with: m.range(at: 2))
                    let replacement = "(\(a)) / (\(b))"
                    if let r = Range(m.range, in: next) {
                        next.replaceSubrange(r, with: replacement)
                    }
                }
                s = next
            }
        }
        let replacements: [(String, String)] = [
            ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"),
            ("\\epsilon", "ε"), ("\\varepsilon", "ε"), ("\\zeta", "ζ"), ("\\eta", "η"),
            ("\\theta", "θ"), ("\\lambda", "λ"), ("\\mu", "μ"), ("\\nu", "ν"),
            ("\\xi", "ξ"), ("\\pi", "π"), ("\\rho", "ρ"), ("\\sigma", "σ"),
            ("\\tau", "τ"), ("\\phi", "φ"), ("\\varphi", "φ"), ("\\chi", "χ"),
            ("\\psi", "ψ"), ("\\omega", "ω"),
            ("\\Gamma", "Γ"), ("\\Delta", "Δ"), ("\\Theta", "Θ"), ("\\Lambda", "Λ"),
            ("\\Pi", "Π"), ("\\Sigma", "Σ"), ("\\Phi", "Φ"), ("\\Psi", "Ψ"), ("\\Omega", "Ω"),
            ("\\infty", "∞"), ("\\pm", "±"), ("\\mp", "∓"), ("\\times", "×"), ("\\cdot", "·"),
            ("\\div", "÷"), ("\\leq", "≤"), ("\\le", "≤"), ("\\geq", "≥"), ("\\ge", "≥"),
            ("\\neq", "≠"), ("\\ne", "≠"), ("\\approx", "≈"), ("\\equiv", "≡"), ("\\sim", "∼"),
            ("\\sum", "∑"), ("\\prod", "∏"), ("\\int", "∫"), ("\\partial", "∂"), ("\\nabla", "∇"),
            ("\\sqrt", "√"), ("\\rightarrow", "→"), ("\\to", "→"), ("\\leftarrow", "←"),
            ("\\Rightarrow", "⇒"), ("\\Leftarrow", "⇐"), ("\\Leftrightarrow", "⇔"), ("\\leftrightarrow", "↔"),
            ("\\in", "∈"), ("\\notin", "∉"), ("\\subset", "⊂"), ("\\subseteq", "⊆"),
            ("\\cup", "∪"), ("\\cap", "∩"), ("\\forall", "∀"), ("\\exists", "∃"),
            ("\\emptyset", "∅"), ("\\dots", "…"), ("\\ldots", "…"), ("\\cdots", "⋯"),
            ("\\left", ""), ("\\right", ""), ("\\,", " "), ("\\;", " "), ("\\quad", "  "),
        ]
        for (k, v) in replacements {
            s = s.replacingOccurrences(of: k, with: v)
        }
        return s.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
    }

    // MARK: - Native HTML Rich-Text Rendering (via system libxml2)

    private func handleInlineHTML(
        _ rawHTML: String,
        style: inout InlineStyle,
        paragraphStyle: NSParagraphStyle
    ) {
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<!--") else { return }

        if trimmed.hasPrefix("</") {
            if let restored = inlineHTMLStack.popLast() {
                style = restored
            }
            return
        }

        // Parse single tag via libxml2 to extract tag name & decoded attributes reliably.
        let nodes = NativeMarkdownHTMLParser.parseFragment(trimmed)
        guard case let .element(name, attrs, _) = nodes.first?.kind else { return }

        switch name {
        case "br":
            output.append(NSAttributedString(string: "\u{2028}", attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
        case "img":
            let src = attrs["src"] ?? ""
            let alt = attrs["alt"] ?? ""
            let width = NativeMarkdownHTMLParser.parseDimension(attrs["width"])
            let height = NativeMarkdownHTMLParser.parseDimension(attrs["height"])
            appendImage(
                source: src,
                altText: alt,
                maxDisplayWidth: width,
                maxDisplayHeight: height,
                linkURL: style.linkURL,
                paragraphStyle: paragraphStyle
            )
        default:
            // Self-closing void tags don't push onto the style stack.
            if trimmed.hasSuffix("/>") { return }
            inlineHTMLStack.append(style)
            applyHTMLInlineTag(name: name, attrs: attrs, to: &style)
        }
    }

    private func applyHTMLInlineTag(name: String, attrs: [String: String], to style: inout InlineStyle) {
        switch name {
        case "b", "strong":
            style.isBold = true
        case "i", "em", "cite", "var":
            style.isItalic = true
        case "u", "ins":
            style.isUnderline = true
        case "s", "del", "strike":
            style.isStrikethrough = true
        case "code", "tt":
            style.isInlineCode = true
        case "kbd":
            style.isKbd = true
        case "mark":
            style.isMark = true
        case "sup":
            style.fontSize = max(9, style.fontSize * 0.78)
            style.baselineOffset = 4
        case "sub":
            style.fontSize = max(9, style.fontSize * 0.78)
            style.baselineOffset = -3
        case "small":
            style.fontSize = max(10, style.fontSize * 0.85)
        case "a":
            if let href = attrs["href"], !href.isEmpty {
                style.linkURL = URL(string: href)
                    ?? href.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
                style.textColor = theme.linkColor
            }
        case "span", "font":
            if let color = NativeMarkdownHTMLParser.parseColor(from: attrs) {
                style.textColor = color
            }
        default:
            if let color = NativeMarkdownHTMLParser.parseColor(from: attrs) {
                style.textColor = color
            }
        }
    }

    private func renderHTMLBlock(_ rawHTML: String, context: BlockContext) {
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Pure HTML comment: hide silently.
        if trimmed.hasPrefix("<!--"), trimmed.hasSuffix("-->") {
            return
        }

        // Cross-block alignment container (e.g. `<div align="center">` followed by blank line + Markdown + `</div>`).
        if let align = NativeMarkdownHTMLParser.standaloneContainerAlignmentOpen(trimmed) {
            blockAlignmentStack.append(align)
            return
        }
        if NativeMarkdownHTMLParser.isStandaloneContainerClose(trimmed) {
            _ = blockAlignmentStack.popLast()
            return
        }

        let nodes = NativeMarkdownHTMLParser.parseFragment(trimmed)
        renderHTMLNodesAsBlocks(nodes, context: context)
    }

    private func renderHTMLNodesAsBlocks(_ nodes: [NativeMarkdownHTMLParser.Node], context: BlockContext) {
        var pendingInlines: [NativeMarkdownHTMLParser.Node] = []

        func flushPendingInlines() {
            guard !pendingInlines.isEmpty else { return }
            let hasVisible = pendingInlines.contains { node in
                switch node.kind {
                case .text(let s): return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                case .element: return true
                }
            }
            if hasVisible {
                let style = makeParagraphStyle(context: context, spacingBefore: 2, spacingAfter: 8, lineHeightMultiple: 1.52)
                var inline = InlineStyle(
                    fontSize: theme.baseFontSize,
                    textColor: context.blockquoteDepth > 0 ? theme.secondaryTextColor : theme.textColor,
                    blockquoteDepth: context.blockquoteDepth,
                    listIndent: listIndent(for: context)
                )
                renderHTMLInlines(pendingInlines, style: inline, paragraphStyle: style)
                output.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: theme.baseFontSize),
                    .paragraphStyle: style,
                ]))
            }
            pendingInlines.removeAll(keepingCapacity: true)
        }

        for node in nodes {
            switch node.kind {
            case .text:
                pendingInlines.append(node)
            case .element(let name, let attrs, let children):
                if Self.isHTMLBlockTag(name) {
                    flushPendingInlines()
                    renderHTMLBlockElement(name: name, attrs: attrs, children: children, context: context)
                } else {
                    pendingInlines.append(node)
                }
            }
        }
        flushPendingInlines()
    }

    private static func isHTMLBlockTag(_ name: String) -> Bool {
        switch name {
        case "div", "p", "center", "section", "article", "header", "footer", "main", "aside", "nav",
             "h1", "h2", "h3", "h4", "h5", "h6",
             "ul", "ol", "li", "blockquote", "pre", "hr",
             "table", "details", "summary", "figure", "figcaption":
            return true
        default:
            return false
        }
    }

    private func renderHTMLBlockElement(
        name: String,
        attrs: [String: String],
        children: [NativeMarkdownHTMLParser.Node],
        context: BlockContext
    ) {
        var childCtx = context
        if name == "center" {
            childCtx.alignment = .center
        } else if let align = NativeMarkdownHTMLParser.parseAlignment(from: attrs) {
            childCtx.alignment = align
        }

        switch name {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(String(name.dropFirst())) ?? 2
            let sizeScale: [CGFloat] = [1.80, 1.48, 1.24, 1.08, 1.00, 0.92]
            let fontSize = round(theme.baseFontSize * sizeScale[max(0, min(5, level - 1))])
            let startLocation = output.length
            let paragraphStyle = makeParagraphStyle(
                context: childCtx,
                spacingBefore: level <= 2 ? 18 : 14,
                spacingAfter: level <= 2 ? 10 : 6,
                lineHeightMultiple: 1.28
            )
            let inline = InlineStyle(
                isBold: true,
                fontSize: fontSize,
                textColor: level == 6 ? theme.secondaryTextColor : theme.textColor,
                blockquoteDepth: childCtx.blockquoteDepth,
                listIndent: listIndent(for: childCtx)
            )
            let titleStart = output.length
            renderHTMLInlines(children, style: inline, paragraphStyle: paragraphStyle)
            let titleText = (output.string as NSString)
                .substring(with: NSRange(location: titleStart, length: output.length - titleStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            output.append(NSAttributedString(string: "\n", attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: inline.textColor,
                .paragraphStyle: paragraphStyle,
            ]))
            if level <= 2, output.length > startLocation {
                output.addAttribute(.cmuxMarkdownHeadingUnderline, value: true, range: NSRange(location: startLocation, length: output.length - startLocation))
            }
            if !titleText.isEmpty {
                let baseSlug = Self.slugify(titleText)
                let count = slugCounts[baseSlug, default: 0]
                slugCounts[baseSlug] = count + 1
                let uniqueSlug = count == 0 ? baseSlug : "\(baseSlug)-\(count)"
                headings.append(NativeMarkdownHeading(
                    id: "\(startLocation)-\(uniqueSlug)",
                    level: level,
                    title: titleText,
                    slug: uniqueSlug,
                    utf16Location: startLocation
                ))
            }

        case "hr":
            renderHorizontalRule(context: childCtx)

        case "blockquote":
            childCtx.blockquoteDepth += 1
            let start = output.length
            renderHTMLNodesAsBlocks(children, context: childCtx)
            if output.length > start {
                output.addAttribute(.cmuxMarkdownBlockquoteDepth, value: childCtx.blockquoteDepth, range: NSRange(location: start, length: output.length - start))
            }

        case "details":
            var summaryNodes: [NativeMarkdownHTMLParser.Node] = []
            var bodyNodes: [NativeMarkdownHTMLParser.Node] = []
            for child in children {
                if case let .element(childName, _, grandChildren) = child.kind, childName == "summary" {
                    summaryNodes.append(contentsOf: grandChildren)
                } else {
                    bodyNodes.append(child)
                }
            }
            let summaryStyle = makeParagraphStyle(context: childCtx, spacingBefore: 6, spacingAfter: 4, lineHeightMultiple: 1.4)
            let titleInline = InlineStyle(isBold: true, fontSize: theme.baseFontSize, textColor: theme.textColor)
            output.append(NSAttributedString(string: "▾ ", attributes: [
                .font: NSFont.systemFont(ofSize: theme.baseFontSize, weight: .semibold),
                .foregroundColor: theme.secondaryTextColor,
                .paragraphStyle: summaryStyle,
            ]))
            if summaryNodes.isEmpty {
                output.append(NSAttributedString(string: "Details", attributes: inlineAttributes(for: titleInline, paragraphStyle: summaryStyle)))
            } else {
                renderHTMLInlines(summaryNodes, style: titleInline, paragraphStyle: summaryStyle)
            }
            output.append(NSAttributedString(string: "\n", attributes: [
                .font: NSFont.systemFont(ofSize: theme.baseFontSize),
                .paragraphStyle: summaryStyle,
            ]))
            var bodyCtx = childCtx
            bodyCtx.blockquoteDepth += 1
            let bodyStart = output.length
            renderHTMLNodesAsBlocks(bodyNodes, context: bodyCtx)
            if output.length > bodyStart {
                output.addAttribute(.cmuxMarkdownBlockquoteDepth, value: bodyCtx.blockquoteDepth, range: NSRange(location: bodyStart, length: output.length - bodyStart))
            }

        case "summary":
            let style = makeParagraphStyle(context: childCtx, spacingBefore: 6, spacingAfter: 4)
            let inline = InlineStyle(isBold: true, fontSize: theme.baseFontSize, textColor: theme.textColor)
            renderHTMLInlines(children, style: inline, paragraphStyle: style)
            output.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: theme.baseFontSize), .paragraphStyle: style]))

        case "ul", "ol":
            let isOrdered = (name == "ol")
            var index = 1
            for child in children {
                guard case let .element(childName, _, itemChildren) = child.kind, childName == "li" else { continue }
                var itemCtx = childCtx
                itemCtx.listDepth += 1
                itemCtx.tightList = true
                let indent = listIndent(for: itemCtx)
                let marker = isOrdered ? "\(index). " : "• "
                index += 1
                let style = makeParagraphStyle(context: itemCtx, spacingBefore: 1, spacingAfter: 4, lineHeightMultiple: 1.48)
                style.firstLineHeadIndent = max(0, indent - 18)
                style.headIndent = indent
                output.append(NSAttributedString(string: marker, attributes: [
                    .font: NSFont.systemFont(ofSize: theme.baseFontSize, weight: .medium),
                    .foregroundColor: theme.secondaryTextColor,
                    .paragraphStyle: style,
                ]))
                let inline = InlineStyle(fontSize: theme.baseFontSize, textColor: theme.textColor, listIndent: indent)
                renderHTMLInlines(itemChildren, style: inline, paragraphStyle: style)
                output.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: theme.baseFontSize), .paragraphStyle: style]))
            }

        case "pre":
            let rawCode = Self.plainText(from: children)
            let trimmedCode = rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode
            let codeFontSize = max(10, theme.baseFontSize - 0.5)
            let codeFont = theme.codeFont(size: codeFontSize, weight: .regular)
            let codeParagraph = NSMutableParagraphStyle()
            codeParagraph.firstLineHeadIndent = 14
            codeParagraph.headIndent = 14
            codeParagraph.tailIndent = -14
            codeParagraph.lineHeightMultiple = 1.38
            let blockID = nextCodeBlockID
            nextCodeBlockID += 1
            let start = output.length
            output.append(NSAttributedString(string: trimmedCode + "\n", attributes: [
                .font: codeFont,
                .foregroundColor: theme.textColor,
                .paragraphStyle: codeParagraph,
                .cmuxMarkdownCodeBlock: blockID,
            ]))
            codeBlocks.append(NativeMarkdownCodeBlock(
                id: blockID,
                language: "",
                code: trimmedCode,
                utf16Range: NSRange(location: start, length: output.length - start)
            ))

        case "table":
            renderHTMLTable(children, context: childCtx)

        default:
            renderHTMLNodesAsBlocks(children, context: childCtx)
        }
    }

    private func renderHTMLTable(_ children: [NativeMarkdownHTMLParser.Node], context: BlockContext) {
        // Collect all <tr> rows across <thead>, <tbody>, <tfoot>, or direct children.
        var rows: [(isHeader: Bool, cells: [(isHeader: Bool, attrs: [String: String], children: [NativeMarkdownHTMLParser.Node])])] = []
        func collectRows(from nodes: [NativeMarkdownHTMLParser.Node], inHeaderSection: Bool) {
            for node in nodes {
                guard case let .element(name, _, sub) = node.kind else { continue }
                switch name {
                case "thead": collectRows(from: sub, inHeaderSection: true)
                case "tbody", "tfoot": collectRows(from: sub, inHeaderSection: false)
                case "tr":
                    var cells: [(Bool, [String: String], [NativeMarkdownHTMLParser.Node])] = []
                    for cell in sub {
                        guard case let .element(cName, cAttrs, cChildren) = cell.kind,
                              cName == "th" || cName == "td" else { continue }
                        cells.append((cName == "th" || inHeaderSection, cAttrs, cChildren))
                    }
                    if !cells.isEmpty {
                        rows.append((inHeaderSection || cells.allSatisfy(\.0), cells))
                    }
                default: break
                }
            }
        }
        collectRows(from: children, inHeaderSection: false)
        guard !rows.isEmpty else { return }

        let columnCount = rows.map { row in
            row.cells.reduce(0) { acc, cell in
                acc + max(1, Int(cell.attrs["colspan"] ?? "1") ?? 1)
            }
        }.max() ?? 1
        guard columnCount > 0 else { return }

        let textTable = NSTextTable()
        textTable.numberOfColumns = columnCount
        textTable.collapsesBorders = true
        textTable.hidesEmptyCells = false
        textTable.setContentWidth(100, type: .percentageValueType)

        for (rowIndex, row) in rows.enumerated() {
            var colCursor = 0
            for cell in row.cells where colCursor < columnCount {
                let colSpan = min(columnCount - colCursor, max(1, Int(cell.attrs["colspan"] ?? "1") ?? 1))
                let rowSpan = max(1, Int(cell.attrs["rowspan"] ?? "1") ?? 1)
                let block = NSTextTableBlock(
                    table: textTable,
                    startingRow: rowIndex,
                    rowSpan: rowSpan,
                    startingColumn: colCursor,
                    columnSpan: colSpan
                )
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setBorderColor(theme.tableBorderColor)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)

                if cell.isHeader {
                    block.backgroundColor = theme.tableHeaderBackground
                } else if rowIndex % 2 == 0 {
                    block.backgroundColor = theme.tableAltRowBackground
                }

                let cellStyle = NSMutableParagraphStyle()
                cellStyle.textBlocks = [block]
                cellStyle.alignment = NativeMarkdownHTMLParser.parseAlignment(from: cell.attrs) ?? .left
                cellStyle.lineHeightMultiple = 1.38

                let inline = InlineStyle(
                    isBold: cell.isHeader,
                    fontSize: theme.baseFontSize - 0.5,
                    textColor: theme.textColor
                )
                let beforeLen = output.length
                renderHTMLInlines(cell.children, style: inline, paragraphStyle: cellStyle)
                if output.length == beforeLen {
                    output.append(NSAttributedString(string: " ", attributes: [
                        .font: NSFont.systemFont(ofSize: theme.baseFontSize - 0.5),
                        .paragraphStyle: cellStyle,
                    ]))
                }
                output.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: theme.baseFontSize - 0.5),
                    .paragraphStyle: cellStyle,
                ]))
                colCursor += colSpan
            }
        }

        let spacer = NSMutableParagraphStyle()
        spacer.minimumLineHeight = 10
        spacer.maximumLineHeight = 10
        output.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 6),
            .paragraphStyle: spacer,
        ]))
    }

    private func renderHTMLInlines(
        _ nodes: [NativeMarkdownHTMLParser.Node],
        style: InlineStyle,
        paragraphStyle: NSParagraphStyle
    ) {
        for node in nodes {
            switch node.kind {
            case .text(let raw):
                // Collapse HTML source newlines/indentation into single spaces like browsers do.
                let normalized = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                guard !normalized.isEmpty else { continue }
                if style.isInlineCode || style.isKbd {
                    output.append(NSAttributedString(string: " \(normalized.trimmingCharacters(in: .whitespaces)) ", attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
                } else {
                    appendTextWithInlineMath(normalized, style: style, paragraphStyle: paragraphStyle)
                }
            case .element(let name, let attrs, let children):
                if name == "br" {
                    output.append(NSAttributedString(string: "\u{2028}", attributes: inlineAttributes(for: style, paragraphStyle: paragraphStyle)))
                } else if name == "img" {
                    let src = attrs["src"] ?? ""
                    let alt = attrs["alt"] ?? ""
                    let width = NativeMarkdownHTMLParser.parseDimension(attrs["width"])
                    let height = NativeMarkdownHTMLParser.parseDimension(attrs["height"])
                    appendImage(
                        source: src,
                        altText: alt,
                        maxDisplayWidth: width,
                        maxDisplayHeight: height,
                        linkURL: style.linkURL,
                        paragraphStyle: paragraphStyle
                    )
                } else {
                    var nested = style
                    applyHTMLInlineTag(name: name, attrs: attrs, to: &nested)
                    renderHTMLInlines(children, style: nested, paragraphStyle: paragraphStyle)
                }
            }
        }
    }

    private static func plainText(from nodes: [NativeMarkdownHTMLParser.Node]) -> String {
        var out = ""
        for node in nodes {
            switch node.kind {
            case .text(let s): out += s
            case .element(_, _, let children): out += plainText(from: children)
            }
        }
        return out
    }
}
