import AppKit
import CmuxAppKitSupportUI
import UniformTypeIdentifiers

// MARK: - Cached Icon Resolver (VSCode-style file & folder icons)

@MainActor
enum FileExplorerIconResolver {
    struct Spec: Equatable {
        let symbolName: String
        let tintColor: NSColor?
    }

    private static let orange = dynamicColor(name: "fileIcon.orange", light: (0xB5, 0x47, 0x08), dark: (0xFF, 0x9F, 0x5A))
    private static let amber = dynamicColor(name: "fileIcon.amber", light: (0x8F, 0x5B, 0x00), dark: (0xF2, 0xC6, 0x5A))
    private static let blue = dynamicColor(name: "fileIcon.blue", light: (0x0A, 0x58, 0xA8), dark: (0x6B, 0xB8, 0xFF))
    private static let cyan = dynamicColor(name: "fileIcon.cyan", light: (0x06, 0x67, 0x7A), dark: (0x64, 0xD2, 0xEE))
    private static let green = dynamicColor(name: "fileIcon.green", light: (0x15, 0x6B, 0x2F), dark: (0x6B, 0xD9, 0x82))
    private static let purple = dynamicColor(name: "fileIcon.purple", light: (0x6E, 0x35, 0xA8), dark: (0xC9, 0x94, 0xFF))
    private static let red = dynamicColor(name: "fileIcon.red", light: (0xA8, 0x24, 0x24), dark: (0xFF, 0x7F, 0x79))
    private static let folderAmber = dynamicColor(name: "folderIcon.amber", light: (0xA3, 0x6E, 0x1E), dark: (0xD9, 0xA6, 0x56))

    private static let exactFilenameSpecs: [String: Spec] = [
        ".gitignore": Spec(symbolName: "arrow.triangle.branch", tintColor: red),
        ".gitattributes": Spec(symbolName: "arrow.triangle.branch", tintColor: red),
        ".gitmodules": Spec(symbolName: "arrow.triangle.branch", tintColor: red),
        ".gitkeep": Spec(symbolName: "arrow.triangle.branch", tintColor: red),
        "dockerfile": Spec(symbolName: "shippingbox", tintColor: blue),
        "makefile": Spec(symbolName: "hammer", tintColor: orange),
        "cmakelists.txt": Spec(symbolName: "hammer", tintColor: orange),
        "package.resolved": Spec(symbolName: "lock", tintColor: nil),
        "package-lock.json": Spec(symbolName: "lock", tintColor: nil),
        "cargo.lock": Spec(symbolName: "lock", tintColor: nil),
        "podfile.lock": Spec(symbolName: "lock", tintColor: nil),
        "bun.lock": Spec(symbolName: "lock", tintColor: nil),
        "pnpm-lock.yaml": Spec(symbolName: "lock", tintColor: nil),
        "yarn.lock": Spec(symbolName: "lock", tintColor: nil),
        "license": Spec(symbolName: "doc.plaintext", tintColor: amber),
        "license.md": Spec(symbolName: "doc.plaintext", tintColor: amber),
        "readme.md": Spec(symbolName: "book.closed", tintColor: cyan),
        "claude.md": Spec(symbolName: "doc.richtext", tintColor: orange),
        "agents.md": Spec(symbolName: "doc.richtext", tintColor: cyan),
    ]

    private static let extensionSpecs: [String: Spec] = [
        // Swift & Apple
        "swift": Spec(symbolName: "swift", tintColor: orange),
        "xcodeproj": Spec(symbolName: "hammer.fill", tintColor: blue),
        "xcworkspace": Spec(symbolName: "hammer.fill", tintColor: blue),
        "xcassets": Spec(symbolName: "photo.stack", tintColor: blue),
        "xcstrings": Spec(symbolName: "globe", tintColor: blue),
        "entitlements": Spec(symbolName: "checkmark.shield", tintColor: purple),
        "plist": Spec(symbolName: "list.bullet.rectangle", tintColor: purple),
        "xcconfig": Spec(symbolName: "slider.horizontal.3", tintColor: purple),

        // Web / JS / TS
        "ts": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "tsx": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "mts": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "cts": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "js": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: amber),
        "jsx": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: amber),
        "mjs": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: amber),
        "cjs": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: amber),
        "html": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: orange),
        "htm": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: orange),
        "css": Spec(symbolName: "paintbrush", tintColor: blue),
        "scss": Spec(symbolName: "paintbrush", tintColor: purple),
        "sass": Spec(symbolName: "paintbrush", tintColor: purple),
        "less": Spec(symbolName: "paintbrush", tintColor: blue),

        // Systems & Backend
        "c": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "h": Spec(symbolName: "h.square", tintColor: purple),
        "cc": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "cpp": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "hpp": Spec(symbolName: "h.square", tintColor: purple),
        "m": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "mm": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "rs": Spec(symbolName: "gearshape", tintColor: orange),
        "go": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: cyan),
        "py": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "pyi": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: blue),
        "rb": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: red),
        "java": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: orange),
        "kt": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: purple),
        "zig": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: amber),
        "sql": Spec(symbolName: "cylinder", tintColor: cyan),

        // Shell
        "sh": Spec(symbolName: "terminal", tintColor: green),
        "zsh": Spec(symbolName: "terminal", tintColor: green),
        "bash": Spec(symbolName: "terminal", tintColor: green),
        "fish": Spec(symbolName: "terminal", tintColor: green),

        // Data & Config
        "json": Spec(symbolName: "curlybraces", tintColor: amber),
        "jsonc": Spec(symbolName: "curlybraces", tintColor: amber),
        "yaml": Spec(symbolName: "slider.horizontal.3", tintColor: red),
        "yml": Spec(symbolName: "slider.horizontal.3", tintColor: red),
        "toml": Spec(symbolName: "slider.horizontal.3", tintColor: purple),
        "xml": Spec(symbolName: "chevron.left.forwardslash.chevron.right", tintColor: orange),
        "ini": Spec(symbolName: "slider.horizontal.3", tintColor: purple),
        "env": Spec(symbolName: "key", tintColor: amber),
        "lock": Spec(symbolName: "lock", tintColor: nil),

        // Docs
        "md": Spec(symbolName: "doc.text", tintColor: cyan),
        "mdx": Spec(symbolName: "doc.text", tintColor: cyan),
        "markdown": Spec(symbolName: "doc.text", tintColor: cyan),
        "txt": Spec(symbolName: "doc.plaintext", tintColor: nil),
        "pdf": Spec(symbolName: "doc.richtext", tintColor: red),

        // Media & Archives
        "png": Spec(symbolName: "photo", tintColor: purple),
        "jpg": Spec(symbolName: "photo", tintColor: purple),
        "jpeg": Spec(symbolName: "photo", tintColor: purple),
        "gif": Spec(symbolName: "photo", tintColor: purple),
        "webp": Spec(symbolName: "photo", tintColor: purple),
        "svg": Spec(symbolName: "photo", tintColor: amber),
        "icns": Spec(symbolName: "photo", tintColor: purple),
        "ico": Spec(symbolName: "photo", tintColor: purple),
        "zip": Spec(symbolName: "doc.zipper", tintColor: amber),
        "tar": Spec(symbolName: "doc.zipper", tintColor: amber),
        "gz": Spec(symbolName: "doc.zipper", tintColor: amber),
        "tgz": Spec(symbolName: "doc.zipper", tintColor: amber),
    ]

    /// Bounded in-memory cache for Finder NSWorkspace icons to avoid repeated LaunchServices lookups during scrolling.
    private static var finderIconCache: [String: NSImage] = [:]
    private static let maxFinderIconCacheEntries = 256
    private static var cachedFinderFolderIcon: NSImage?

    @discardableResult
    static func clearFinderIconCache() -> Int {
        let count = finderIconCache.count + (cachedFinderFolderIcon == nil ? 0 : 1)
        finderIconCache.removeAll(keepingCapacity: false)
        cachedFinderFolderIcon = nil
        return count
    }

    static func resolveSpec(
        name: String,
        isDirectory: Bool,
        isExpanded: Bool,
        style: FileExplorerStyle
    ) -> Spec {
        let useMonochromeStyle = style == .terminalStealth
        if isDirectory {
            let lower = name.lowercased()
            let ext = (lower as NSString).pathExtension
            if ext == "xcodeproj" || ext == "xcworkspace" {
                return Spec(
                    symbolName: "hammer.fill",
                    tintColor: useMonochromeStyle ? style.folderIconTint : blue
                )
            }
            if ext == "xcassets" || ext == "icon" {
                return Spec(
                    symbolName: "photo.stack",
                    tintColor: useMonochromeStyle ? style.folderIconTint : blue
                )
            }
            let symbolName = isExpanded ? "folder" : "folder.fill"
            let tint: NSColor
            if useMonochromeStyle {
                tint = style.folderIconTint
            } else if style == .highDensity {
                tint = folderAmber
            } else {
                tint = style.folderIconTint
            }
            return Spec(symbolName: symbolName, tintColor: tint)
        }

        let lower = name.lowercased()
        if let exact = exactFilenameSpecs[lower] {
            return Spec(
                symbolName: exact.symbolName,
                tintColor: useMonochromeStyle ? style.fileIconTint : (exact.tintColor ?? style.fileIconTint)
            )
        }

        let ext = (lower as NSString).pathExtension
        if !ext.isEmpty, let matched = extensionSpecs[ext] {
            return Spec(
                symbolName: matched.symbolName,
                tintColor: useMonochromeStyle ? style.fileIconTint : (matched.tintColor ?? style.fileIconTint)
            )
        }

        return Spec(symbolName: "doc", tintColor: style.fileIconTint)
    }

    static func finderIcon(forName name: String, isDirectory: Bool) -> NSImage {
        if isDirectory {
            if let cached = cachedFinderFolderIcon {
                return cached
            }
            let icon = NSWorkspace.shared.icon(for: .folder)
            cachedFinderFolderIcon = icon
            return icon
        }
        let ext = (name as NSString).pathExtension.lowercased()
        if let cached = finderIconCache[ext] {
            return cached
        }
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        if finderIconCache.count >= maxFinderIconCacheEntries {
            finderIconCache.removeAll(keepingCapacity: true)
        }
        finderIconCache[ext] = icon
        return icon
    }

    static func gitBadgeText(for status: GitFileStatus, isDirectory: Bool) -> String {
        if isDirectory {
            return "●"
        }
        switch status {
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .untracked: return "U"
        }
    }

    private static func dynamicColor(
        name: String,
        light: (Int, Int, Int),
        dark: (Int, Int, Int)
    ) -> NSColor {
        let lightColor = NSColor(
            srgbRed: CGFloat(light.0) / 255,
            green: CGFloat(light.1) / 255,
            blue: CGFloat(light.2) / 255,
            alpha: 1
        )
        let darkColor = NSColor(
            srgbRed: CGFloat(dark.0) / 255,
            green: CGFloat(dark.1) / 255,
            blue: CGFloat(dark.2) / 255,
            alpha: 1
        )
        return NSColor(name: NSColor.Name("cmux.fileExplorer.\(name)")) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColor : lightColor
        }
    }
}

// MARK: - Cell View

final class FileExplorerCellView: NSTableCellView {
    private let iconView = CmuxResolvedIconImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let trailingStack = NSStackView()
    private let symlinkBadgeLabel = NSTextField(labelWithString: "↪")
    private let gitBadgeLabel = NSTextField(labelWithString: "")
    private let loadingIndicator = NSProgressIndicator()
    private var trackingArea: NSTrackingArea?
    var onHover: ((Bool) -> Void)?

    private var iconWidthConstraint: NSLayoutConstraint!
    private var iconHeightConstraint: NSLayoutConstraint!
    private var iconToTextConstraint: NSLayoutConstraint!
    private var nameLabelTrailingToStackConstraint: NSLayoutConstraint!
    private var nameLabelTrailingToContainerConstraint: NSLayoutConstraint!

    private var lastAppliedStyle: FileExplorerStyle?
    private var lastAppliedIconKey: String?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        symlinkBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        symlinkBadgeLabel.font = CmuxSidebarFontScaleObserver.systemFont(ofSize: 10, weight: .regular)
        symlinkBadgeLabel.textColor = .tertiaryLabelColor
        symlinkBadgeLabel.alignment = .center
        symlinkBadgeLabel.isHidden = true
        symlinkBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        symlinkBadgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        gitBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        gitBadgeLabel.font = CmuxSidebarFontScaleObserver.monospacedSystemFont(ofSize: 10, weight: .semibold)
        gitBadgeLabel.alignment = .center
        gitBadgeLabel.isHidden = true
        gitBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        gitBadgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isHidden = true
        loadingIndicator.setAccessibilityIdentifier("FileExplorerLoadingIndicator")
        NSLayoutConstraint.activate([
            loadingIndicator.widthAnchor.constraint(equalToConstant: 12),
            loadingIndicator.heightAnchor.constraint(equalToConstant: 12),
        ])

        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 4
        trailingStack.detachesHiddenViews = true
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingStack.addArrangedSubview(symlinkBadgeLabel)
        trailingStack.addArrangedSubview(gitBadgeLabel)
        trailingStack.addArrangedSubview(loadingIndicator)

        addSubview(iconView)
        addSubview(nameLabel)
        addSubview(trailingStack)

        iconWidthConstraint = iconView.widthAnchor.constraint(equalToConstant: 16)
        iconHeightConstraint = iconView.heightAnchor.constraint(equalToConstant: 16)
        iconToTextConstraint = nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidthConstraint,
            iconHeightConstraint,

            iconToTextConstraint,
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        nameLabelTrailingToStackConstraint = nameLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: trailingStack.leadingAnchor,
            constant: -4
        )
        nameLabelTrailingToContainerConstraint = nameLabel.trailingAnchor.constraint(
            equalTo: trailingAnchor,
            constant: -4
        )
        nameLabelTrailingToStackConstraint.isActive = false
        nameLabelTrailingToContainerConstraint.isActive = true
    }

    func configure(with node: FileExplorerNode, gitStatus: GitFileStatus? = nil, isExpanded: Bool = false) {
        assert(Thread.isMainThread, "AppKit image updates must run on the main thread")
        let style = FileExplorerStyle.current
        if nameLabel.stringValue != node.name {
            nameLabel.stringValue = node.name
        }
        if lastAppliedStyle != style || nameLabel.font != style.nameFont {
            lastAppliedStyle = style
            nameLabel.font = style.nameFont
            let scaledIcon = max(14, ceil(CmuxSidebarFontScaleObserver.scaledSize(style.iconSize + 2)))
            iconWidthConstraint.constant = scaledIcon
            iconHeightConstraint.constant = scaledIcon
            iconToTextConstraint.constant = style.iconToTextSpacing
            lastAppliedIconKey = nil
        }

        let isLightAppearance = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
        let iconBoxSize = iconWidthConstraint.constant

        if style == .finder {
            let ext = node.isDirectory ? "__dir__" : (node.name as NSString).pathExtension.lowercased()
            let resolvedTint = node.isDirectory ? style.folderIconTint : style.fileIconTint
            let iconKey = "finder:\(ext):\(iconBoxSize):\(ObjectIdentifier(resolvedTint))"
            if lastAppliedIconKey != iconKey {
                lastAppliedIconKey = iconKey
                iconView.apply(CmuxResolvedIconRequest(
                    source: .image(FileExplorerIconResolver.finderIcon(forName: node.name, isDirectory: node.isDirectory)),
                    size: NSSize(width: iconBoxSize, height: iconBoxSize),
                    tintColor: resolvedTint
                ))
            }
        } else if style != .terminalStealth,
                  let vsIcon = node.isDirectory
                    ? VSCodeIconsRegistry.shared.icon(forFolderName: node.name, isExpanded: isExpanded, isLight: isLightAppearance)
                    : VSCodeIconsRegistry.shared.icon(forFileName: node.name, isLight: isLightAppearance) {
            let iconKey = "vsi:\(node.isDirectory ? "d" : "f"):\(isExpanded ? 1 : 0):\(isLightAppearance ? 1 : 0):\(node.name.lowercased()):\(iconBoxSize)"
            if lastAppliedIconKey != iconKey {
                lastAppliedIconKey = iconKey
                iconView.apply(CmuxResolvedIconRequest(
                    source: .image(vsIcon.nsImage),
                    size: NSSize(width: iconBoxSize, height: iconBoxSize),
                    tintColor: nil
                ))
            }
        } else {
            let spec = FileExplorerIconResolver.resolveSpec(
                name: node.name,
                isDirectory: node.isDirectory,
                isExpanded: isExpanded,
                style: style
            )
            let resolvedTint = spec.tintColor ?? (node.isDirectory ? style.folderIconTint : style.fileIconTint)
            let iconKey = "\(style.rawValue):\(spec.symbolName):\(ObjectIdentifier(resolvedTint)):\(iconBoxSize)"
            if lastAppliedIconKey != iconKey {
                lastAppliedIconKey = iconKey
                iconView.apply(CmuxResolvedIconRequest(
                    source: .systemSymbol(name: spec.symbolName, accessibilityDescription: nil),
                    size: NSSize(width: iconBoxSize, height: iconBoxSize),
                    tintColor: resolvedTint,
                    symbolWeight: style.iconWeight
                ))
            }
        }

        // Trailing accessories: symlink indicator, git status badge/dot, loading spinner
        let showSpinner = node.isLoading
        let showSymlink = node.isSymlink && !showSpinner
        let showGitBadge = gitStatus != nil && !showSpinner

        if loadingIndicator.isHidden != !showSpinner {
            loadingIndicator.isHidden = !showSpinner
            if showSpinner {
                loadingIndicator.startAnimation(nil)
            } else {
                loadingIndicator.stopAnimation(nil)
            }
        }
        if symlinkBadgeLabel.isHidden != !showSymlink {
            symlinkBadgeLabel.font = CmuxSidebarFontScaleObserver.systemFont(ofSize: 10, weight: .regular)
            symlinkBadgeLabel.isHidden = !showSymlink
        }
        if let gitStatus, showGitBadge {
            let badgeText = FileExplorerIconResolver.gitBadgeText(for: gitStatus, isDirectory: node.isDirectory)
            if gitBadgeLabel.stringValue != badgeText {
                gitBadgeLabel.stringValue = badgeText
            }
            gitBadgeLabel.font = node.isDirectory
                ? CmuxSidebarFontScaleObserver.systemFont(ofSize: 7.5, weight: .regular)
                : CmuxSidebarFontScaleObserver.monospacedSystemFont(ofSize: 10, weight: .semibold)
            gitBadgeLabel.textColor = style.gitColor(for: gitStatus)
            if gitBadgeLabel.isHidden {
                gitBadgeLabel.isHidden = false
            }
        } else if !gitBadgeLabel.isHidden {
            gitBadgeLabel.isHidden = true
        }

        let showsTrailing = showSpinner || showSymlink || showGitBadge
        if trailingStack.isHidden != !showsTrailing {
            trailingStack.isHidden = !showsTrailing
        }
        if showsTrailing {
            if nameLabelTrailingToContainerConstraint.isActive {
                nameLabelTrailingToContainerConstraint.isActive = false
                nameLabelTrailingToStackConstraint.isActive = true
            }
        } else {
            if nameLabelTrailingToStackConstraint.isActive {
                nameLabelTrailingToStackConstraint.isActive = false
                nameLabelTrailingToContainerConstraint.isActive = true
            }
        }

        if let error = node.error {
            nameLabel.textColor = .systemRed
            nameLabel.toolTip = error
        } else if let gitStatus {
            nameLabel.textColor = style.gitColor(for: gitStatus)
            nameLabel.toolTip = node.path
        } else {
            nameLabel.textColor = .labelColor
            nameLabel.toolTip = node.path
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
    }
}
