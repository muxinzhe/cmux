import CmuxCommandPalette
import CmuxTerminal
import Foundation

extension ContentView {
    func commandPaletteSurfaceKindLabel(for panelType: PanelType) -> String {
        switch panelType {
        case .terminal:
            return String(localized: "commandPalette.kind.terminal", defaultValue: "Terminal")
        case .browser:
            return String(localized: "commandPalette.kind.browser", defaultValue: "Browser")
        case .markdown:
            return String(localized: "commandPalette.kind.markdown", defaultValue: "Markdown")
        case .filePreview:
            return String(localized: "commandPalette.kind.filePreview", defaultValue: "File Preview")
        case .rightSidebarTool:
            return String(localized: "commandPalette.kind.rightSidebarTool", defaultValue: "Tool")
        case .customSidebar:
            return String(localized: "commandPalette.kind.customSidebar", defaultValue: "Custom Sidebar")
        case .simulator: return String(localized: "commandPalette.kind.simulator", defaultValue: "Simulator")
        case .agentSession:
            return String(localized: "commandPalette.kind.agentSession", defaultValue: "Agent")
        case .project:
            return String(localized: "commandPalette.kind.project", defaultValue: "Project")
        case .extensionBrowser:
            return String(localized: "sidebar.extensions.browser.title", defaultValue: "Sidebar Extensions")
        case .workspaceTodo:
            return String(localized: "commandPalette.kind.workspaceTodo", defaultValue: "Todos")
        case .coderouterGuide:
            return String(localized: "coderouter.guide.title", defaultValue: "coderouter")
        case .notifications:
            return String(localized: "notifications.title", defaultValue: "Notifications")
        case .cloudVMLoading:
            return String(localized: "commandPalette.kind.cloudVMLoading", defaultValue: "Cloud VM")
        case .mobilePairing:
            return String(localized: "command.mobileConnect.subtitle", defaultValue: "Tailscale")
        case .accountSignIn:
            return String(localized: "settings.section.account", defaultValue: "Account")
        case .cloudVPNSetup:
            return String(localized: "cloud.vpn.setup.title", defaultValue: "Cloud VPN")
        case .chief:
            return ChiefStrings.chiefName
        }
    }
    func commandPaletteSurfaceKeywords(for panelType: PanelType) -> [String] {
        switch panelType {
        case .terminal:
            return ["terminal", "shell", "console"]
        case .browser:
            return ["browser", "web", "page"]
        case .markdown:
            return ["markdown", "note", "preview"]
        case .filePreview:
            return ["file", "preview", "text", "pdf", "image", "audio", "video"]
        case .rightSidebarTool:
            return ["tool", "files", "find", "vault", "sidebar"]
        case .customSidebar:
            return ["custom", "sidebar", "pane"]
        case .simulator: return ["simulator", "iphone", "ipad", "ios"]
        case .agentSession:
            return ["agent", "codex", "claude", "opencode", "react", "solid"]
        case .project:
            return ["project", "xcode", "build", "settings", "schemes", "targets"]
        case .extensionBrowser:
            return ["sidebar", "extensions", "extensionkit", "browser"]
        case .workspaceTodo:
            return ["todo", "todos", "checklist", "task", "status"]
        case .coderouterGuide:
            return ["coderouter", "guide", "help", "cloud", "accounts"]
        case .notifications:
            return ["notifications", "alerts", "feed"]
        case .cloudVMLoading:
            return ["cloud", "vm", "loading"]
        case .mobilePairing:
            return ContentView.commandPaletteMobileConnectKeywords
        case .accountSignIn:
            return ["account", "auth", "profile", "sign in"]
        case .cloudVPNSetup:
            return ["cloud", "vpn", "network", "private address"]
        case .chief:
            return ["chief", "home", "chat", "messages", "assistant", "agent"]
        }
    }

    /// Maps built-in palette commands back to their configurable action identifiers.
    func commandPaletteConfigActionID(for commandId: String) -> String? {
        switch commandId {
        case "palette.newTerminalTab":
            return CmuxSurfaceTabBarBuiltInAction.newTerminal.configID
        case "palette.newBrowserTab":
            return CmuxSurfaceTabBarBuiltInAction.newBrowser.configID
        case "palette.newSimulatorPane":
            return CmuxSurfaceTabBarBuiltInAction.newSimulator.configID
        case "palette.terminalSplitRight":
            return CmuxSurfaceTabBarBuiltInAction.splitRight.configID
        case "palette.terminalSplitDown":
            return CmuxSurfaceTabBarBuiltInAction.splitDown.configID
        case Self.commandPaletteCopyActionCommandID(.copyWorkingDirectory):
            return CmuxSurfaceTabBarBuiltInAction.copyWorkingDirectory.configID
        case Self.commandPaletteCopyActionCommandID(.copyProjectRoot):
            return CmuxSurfaceTabBarBuiltInAction.copyProjectRoot.configID
        case Self.commandPaletteCopyActionCommandID(.copyScreen):
            return CmuxSurfaceTabBarBuiltInAction.copyScreen.configID
        default:
            return nil
        }
    }

    /// Palette command id for a built-in copy action, e.g.
    /// `palette.copyWorkingDirectory` for `cmux.copyWorkingDirectory`.
    static func commandPaletteCopyActionCommandID(_ action: CmuxSurfaceTabBarBuiltInAction) -> String {
        "palette." + action.configID.replacingOccurrences(of: "cmux.", with: "")
    }

    /// Palette context key indicating that the selected workspace is remotely managed.
    static let commandPaletteWorkspaceIsRemoteKey = CommandPaletteContextKeys(
        rawValue: "workspace.isRemote"
    )
    static let commandPaletteLaunchClaudeTeamsCommandID = "palette.launchClaudeTeams"
    static let commandPaletteLaunchCodexTeamsCommandID = "palette.launchCodexTeams"
    static let commandPaletteLaunchOpenCodeCommandID = "palette.launchOpenCode"

    /// Builds launcher commands from availability already resolved away from the main actor.
    static func commandPaletteAgentLauncherContributions(
        availableProviders: Set<AgentSessionProviderID>
    ) -> [CommandPaletteCommandContribution] {
        let canLaunchFromCurrentWorkspace: (CommandPaletteContextSnapshot) -> Bool = { snapshot in
            snapshot.bool(CommandPaletteContextKeys.hasWorkspace)
                && !snapshot.bool(commandPaletteWorkspaceIsRemoteKey)
        }

        var contributions: [CommandPaletteCommandContribution] = []
        if availableProviders.contains(.claude) {
            contributions.append(CommandPaletteCommandContribution(
                commandId: commandPaletteLaunchClaudeTeamsCommandID,
                title: { _ in
                    String(
                        localized: "menu.help.claudeCodeTeams",
                        defaultValue: "Claude Code Teams"
                    )
                },
                subtitle: { _ in "cmux claude-teams" },
                keywords: ["claude", "claude-teams", "teams", "agent", "launcher"],
                when: canLaunchFromCurrentWorkspace
            ))
        }
        if availableProviders.contains(.codex) {
            contributions.append(CommandPaletteCommandContribution(
                commandId: commandPaletteLaunchCodexTeamsCommandID,
                title: { _ in
                    String(
                        localized: "menu.help.codexTeams",
                        defaultValue: "Codex Teams"
                    )
                },
                subtitle: { _ in "cmux codex-teams" },
                keywords: ["codex", "codex-teams", "teams", "agent", "launcher"],
                when: canLaunchFromCurrentWorkspace
            ))
        }
        if availableProviders.contains(.opencode) {
            contributions.append(CommandPaletteCommandContribution(
                commandId: commandPaletteLaunchOpenCodeCommandID,
                title: { _ in
                    String(
                        localized: "menu.help.ohMyOpenCode",
                        defaultValue: "oh-my-opencode"
                    )
                },
                subtitle: { _ in "cmux omo" },
                keywords: ["opencode", "omo", "agent", "launcher"],
                when: canLaunchFromCurrentWorkspace
            ))
        }
        return contributions
    }

    /// Formats the exact bundled-CLI command injected into the new terminal tab.
    nonisolated static func commandPaletteAgentLauncherShellInput(
        cliURL: URL,
        subcommand: String
    ) -> String {
        "\(cliURL.path.terminalShellEscaped) \(subcommand.terminalShellEscaped)\n"
    }

    /// Registers thin palette handlers that delegate launch ownership to the bundled CLI.
    func registerAgentLauncherCommandPaletteHandlers(
        _ registry: inout CommandPaletteHandlerRegistry
    ) {
        registry.register(commandId: Self.commandPaletteLaunchClaudeTeamsCommandID) {
            startCommandPaletteAgentLauncherActivation(provider: .claude, subcommand: "claude-teams")
        }
        registry.register(commandId: Self.commandPaletteLaunchCodexTeamsCommandID) {
            startCommandPaletteAgentLauncherActivation(provider: .codex, subcommand: "codex-teams")
        }
        registry.register(commandId: Self.commandPaletteLaunchOpenCodeCommandID) {
            startCommandPaletteAgentLauncherActivation(provider: .opencode, subcommand: "omo")
        }
    }
}
