import CmuxSyntaxHighlighting
import Testing

@Suite("Cmux token palette")
struct TokenPaletteTests {
    @Test("Dark keywords use VS Code Dark+ palette")
    func darkKeywordIsProductBlue() {
        #expect(TokenPalette.cmuxDark.keyword.hexString == "#569CD6")
        #expect(TokenPalette.cmuxDark.controlKeyword.hexString == "#C586C0")
        #expect(TokenPalette.cmuxDark.function.hexString == "#DCDCAA")
        #expect(TokenTheme.dark.palette.keyword == TokenPalette.cmuxDark.keyword)
    }

    @Test("Light keywords use VS Code Light+ palette")
    func lightKeywordIsReadableProductBlue() {
        #expect(TokenPalette.cmuxLight.keyword.hexString == "#0000FF")
        #expect(TokenPalette.cmuxLight.controlKeyword.hexString == "#AF00DB")
        #expect(TokenPalette.cmuxLight.function.hexString == "#795E26")
        #expect(TokenPalette.cmuxLight.type.hexString == "#267F99")
        #expect(TokenPalette.cmuxLight.regexp.hexString == "#811F3F")
        #expect(TokenTheme.light.palette.keyword == TokenPalette.cmuxLight.keyword)
    }

    @Test("Surfaces keep VS Code foreground and comments")
    func neutralsMatchMarketingTokens() {
        #expect(TokenPalette.cmuxDark.foreground.hexString == "#D4D4D4")
        #expect(TokenPalette.cmuxLight.foreground.hexString == "#000000")
        #expect(TokenPalette.cmuxLight.comment.hexString == "#008000")
    }

    @Test("Parses hash and bare hex")
    func tokenColorParsesHex() throws {
        let hashed = try #require(TokenColor(hex: "#0091ff"))
        let bare = try #require(TokenColor(hex: "0091FF"))
        #expect(hashed == bare)
        #expect(hashed.hexKey == "0091FF")
        #expect(TokenColor(hex: "nope") == nil)
    }
}
