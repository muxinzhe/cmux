/// Product token colors for File Preview.
///
/// Surfaces stay on Ghostty `PanelAppearance`. These values only color
/// tokens, the caret-line wash, and indent guides. Keyword / type / regexp
/// channels are the published cmux product blues from `web/app/globals.css`:
/// `#0088FF` / `#0073D9` / `#006DC1` in light, `#0091FF` in dark.
public struct TokenPalette: Sendable, Equatable {
    /// Default / unsubstituted text.
    public let foreground: TokenColor
    /// Comments and quotes.
    public let comment: TokenColor
    /// Storage & declaration keywords (`func`, `struct`, `let`, `true`, tags).
    public let keyword: TokenColor
    /// Control-flow & import keywords (`if`, `else`, `for`, `return`, `import`).
    public let controlKeyword: TokenColor
    /// Function and method names.
    public let function: TokenColor
    /// Types, class names, and builtins.
    public let type: TokenColor
    /// String literals.
    public let string: TokenColor
    /// Numbers and numeric literals.
    public let number: TokenColor
    /// Attributes, properties, JSON keys, macros, and constants.
    public let attribute: TokenColor
    /// Variables and parameters.
    public let variable: TokenColor
    /// Regular expressions and escape sequences.
    public let regexp: TokenColor
    /// Caret-line wash. Chrome applies ``currentLineAlpha``.
    public let currentLine: TokenColor
    /// Opacity for ``currentLine`` (0...1).
    public let currentLineAlpha: Double
    /// Indent-guide stroke.
    public let indentGuide: TokenColor
    /// Opacity for ``indentGuide`` (0...1).
    public let indentGuideAlpha: Double

    /// VS Code Dark+ palette.
    public static let cmuxDark = TokenPalette(
        foreground: TokenColor(red: 0xD4, green: 0xD4, blue: 0xD4),
        comment: TokenColor(red: 0x6A, green: 0x99, blue: 0x55),
        keyword: TokenColor(red: 0x56, green: 0x9C, blue: 0xD6),
        controlKeyword: TokenColor(red: 0xC5, green: 0x86, blue: 0xC0),
        function: TokenColor(red: 0xDC, green: 0xDC, blue: 0xAA),
        type: TokenColor(red: 0x4E, green: 0xC9, blue: 0xB0),
        string: TokenColor(red: 0xCE, green: 0x91, blue: 0x78),
        number: TokenColor(red: 0xB5, green: 0xCE, blue: 0xA8),
        attribute: TokenColor(red: 0x4F, green: 0xC1, blue: 0xFF),
        variable: TokenColor(red: 0x9C, green: 0xDC, blue: 0xFE),
        regexp: TokenColor(red: 0xD1, green: 0x69, blue: 0x69),
        currentLine: TokenColor(red: 0x00, green: 0x91, blue: 0xFF),
        currentLineAlpha: 0.12,
        indentGuide: TokenColor(red: 0xA3, green: 0xA3, blue: 0xA3),
        indentGuideAlpha: 0.35
    )

    /// VS Code Light+ palette.
    public static let cmuxLight = TokenPalette(
        foreground: TokenColor(red: 0x00, green: 0x00, blue: 0x00),
        comment: TokenColor(red: 0x00, green: 0x80, blue: 0x00),
        keyword: TokenColor(red: 0x00, green: 0x00, blue: 0xFF),
        controlKeyword: TokenColor(red: 0xAF, green: 0x00, blue: 0xDB),
        function: TokenColor(red: 0x79, green: 0x5E, blue: 0x26),
        type: TokenColor(red: 0x26, green: 0x7F, blue: 0x99),
        string: TokenColor(red: 0xA3, green: 0x15, blue: 0x15),
        number: TokenColor(red: 0x09, green: 0x86, blue: 0x58),
        attribute: TokenColor(red: 0x04, green: 0x51, blue: 0xA5),
        variable: TokenColor(red: 0x00, green: 0x10, blue: 0x80),
        regexp: TokenColor(red: 0x81, green: 0x1F, blue: 0x3F),
        currentLine: TokenColor(red: 0x00, green: 0x88, blue: 0xFF),
        currentLineAlpha: 0.08,
        indentGuide: TokenColor(red: 0x73, green: 0x73, blue: 0x73),
        indentGuideAlpha: 0.35
    )

    /// Color assigned to `role` in this palette.
    ///
    /// - Parameter role: Semantic token role.
    /// - Returns: The color for that role.
    public func color(for role: TokenRole) -> TokenColor {
        switch role {
        case .foreground:
            return foreground
        case .comment:
            return comment
        case .keyword:
            return keyword
        case .controlKeyword:
            return controlKeyword
        case .function:
            return function
        case .type:
            return type
        case .string:
            return string
        case .number:
            return number
        case .attribute:
            return attribute
        case .variable:
            return variable
        case .regexp:
            return regexp
        }
    }
}
