import CmuxCommandPalette
import AppKit
import Foundation

extension ContentView {
    static let commandPaletteProUpgradeCommandId = "palette.pro.upgrade"
    static let commandPaletteProWelcomeChecklistCommandId = "palette.pro.welcomeChecklist"

    static func commandPaletteProCommandContributions() -> [CommandPaletteCommandContribution] {
        []
    }

    func registerProCommandHandlers(_ registry: inout CommandPaletteHandlerRegistry) {
        registry.register(commandId: Self.commandPaletteProUpgradeCommandId) {}
        registry.register(commandId: Self.commandPaletteProWelcomeChecklistCommandId) {}
    }
}
