import AppKit
import CmuxFoundation
import SwiftUI

// MARK: - Unified Native Typography Sync (GlobalFontMagnification + Sidebar Font Size + Code Font Family)

/// Live observable mirror of `sidebar.fontSize` (`GhosttyConfig.sidebarFontSize`) so
/// SwiftUI sidebar/git views re-render immediately whenever the user changes
/// Sidebar Font Size or reloads Ghostty config.
@MainActor
final class CmuxSidebarFontScaleObserver: ObservableObject {
    static let shared = CmuxSidebarFontScaleObserver()

    @Published private(set) var sidebarScale: CGFloat
    @Published private(set) var revision: UInt64 = 0

    private var observers: [NSObjectProtocol] = []
    private var magnificationObserver: GlobalFontMagnificationChangeObserver?

    private init() {
        self.sidebarScale = Self.currentSidebarScale()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .ghosttySidebarFontSizeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        observers.append(center.addObserver(
            forName: .ghosttyTerminalFontSizeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        observers.append(center.addObserver(
            forName: .ghosttyConfigDidReload,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        magnificationObserver = GlobalFontMagnificationChangeObserver { [weak self] in
            self?.refresh()
        }
    }

    nonisolated static func currentSidebarScale() -> CGFloat {
        SidebarTabItemFontScale.scale(for: GhosttyConfig.loadForCmux().sidebarFontSize)
    }

    nonisolated static var combinedScale: CGFloat {
        GlobalFontMagnification.scale * currentSidebarScale()
    }

    nonisolated static func scaledSize(_ base: CGFloat) -> CGFloat {
        max(1, base * combinedScale)
    }

    nonisolated static func systemFont(ofSize base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: scaledSize(base), weight: weight)
    }

    nonisolated static func monospacedSystemFont(ofSize base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: scaledSize(base), weight: weight)
    }

    nonisolated static func monospacedDigitSystemFont(ofSize base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: scaledSize(base), weight: weight)
    }

    private func refresh() {
        sidebarScale = Self.currentSidebarScale()
        revision &+= 1
    }
}

/// Resolves the user's configured Ghostty monospace font family & size (falling back to SF Mono)
/// scaled by `GlobalFontMagnification`, shared across File Preview and Git Diff viewers.
enum CmuxCodeFontResolver {
    /// Returns the unmagnified terminal base font size from Ghostty config (e.g. 13pt).
    /// Note: `GhosttyConfig.loadForCmux().fontSize` is already scaled by `GlobalFontMagnification`
    /// inside GhosttyConfig, so dividing by `GlobalFontMagnification.scale` recovers the base pt size.
    static var terminalBaseFontSize: CGFloat {
        let scale = max(0.01, GlobalFontMagnification.scale)
        let raw = GhosttyConfig.loadForCmux().fontSize / scale
        return min(max(raw, 8), 36)
    }

    /// Returns the live terminal font (family + size, already magnified via `GlobalFontMagnification`).
    static func terminalFont(weight: NSFont.Weight = .regular) -> NSFont {
        font(baseSize: terminalBaseFontSize, weight: weight)
    }

    static func font(baseSize: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let pointSize = GlobalFontMagnification.scaledSize(baseSize)
        let configuredFamily = GhosttyConfig.loadForCmux().fontFamily
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !configuredFamily.isEmpty {
            let baseDescriptor = NSFontDescriptor(fontAttributes: [.family: configuredFamily])
            let descriptor: NSFontDescriptor
            if weight != .regular {
                descriptor = baseDescriptor.addingAttributes([
                    .traits: [NSFontDescriptor.TraitKey.weight: weight]
                ])
            } else {
                descriptor = baseDescriptor
            }
            if let resolved = NSFont(descriptor: descriptor, size: pointSize) {
                return resolved
            }
            if let direct = NSFont(name: configuredFamily, size: pointSize) {
                return direct
            }
        }
        return NSFont.monospacedSystemFont(ofSize: pointSize, weight: weight)
    }
}

extension View {
    /// Applies a system font scaled by BOTH `app.globalFontMagnification` and `sidebar.fontSize`.
    func cmuxSidebarFont(
        size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        sidebarScale: CGFloat = 1.0,
        monospacedDigit: Bool = false
    ) -> some View {
        cmuxFont(
            size: max(1, size * sidebarScale),
            weight: weight,
            design: design,
            monospacedDigit: monospacedDigit
        )
    }
}

// MARK: - Exact VS Code Codicon Vector Icons (pure SwiftUI Shapes, zero Canvas overhead)

/// VS Code `codicon-source-control` icon:
/// vertical stem connecting top & bottom circles, with a third circle branching
/// from the upper-right curving into the bottom circle.
struct VSCodeSourceControlIcon: View {
    var size: CGFloat = 15
    var lineWidth: CGFloat = 1.45

    var body: some View {
        SourceControlShape()
            .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
    }

    private struct SourceControlShape: Shape {
        func path(in rect: CGRect) -> Path {
            let w = rect.width
            let h = rect.height
            let r = min(w, h) * 0.145
            let leftX = rect.minX + w * 0.30
            let rightX = rect.minX + w * 0.72
            let topY = rect.minY + h * 0.21
            let rightY = rect.minY + h * 0.34
            let bottomY = rect.minY + h * 0.79

            var path = Path()
            // Vertical stem
            path.move(to: CGPoint(x: leftX, y: topY + r))
            path.addLine(to: CGPoint(x: leftX, y: bottomY - r))

            // Curved branch from right circle into lower stem
            path.move(to: CGPoint(x: rightX, y: rightY + r))
            path.addCurve(
                to: CGPoint(x: leftX, y: bottomY - r - h * 0.04),
                control1: CGPoint(x: rightX, y: bottomY - r - h * 0.08),
                control2: CGPoint(x: leftX + (rightX - leftX) * 0.35, y: bottomY - r - h * 0.16)
            )

            // Three hollow circles
            for center in [
                CGPoint(x: leftX, y: topY),
                CGPoint(x: leftX, y: bottomY),
                CGPoint(x: rightX, y: rightY)
            ] {
                path.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }
            return path
        }
    }
}

/// Exact `vscode-git-graph` toolbar icon: parallel commit rails with nodes and a merge branch.
struct VSCodeGitGraphIcon: View {
    var size: CGFloat = 15
    var lineWidth: CGFloat = 1.35

    var body: some View {
        ZStack {
            RailsShape()
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            DotsShape()
                .fill()
        }
        .frame(width: size, height: size)
    }

    private struct RailsShape: Shape {
        func path(in rect: CGRect) -> Path {
            let w = rect.width
            let h = rect.height
            let x1 = rect.minX + w * 0.26
            let x2 = rect.minX + w * 0.62
            let x3 = rect.minX + w * 0.80

            var path = Path()
            path.move(to: CGPoint(x: x1, y: rect.minY + h * 0.14))
            path.addLine(to: CGPoint(x: x1, y: rect.minY + h * 0.86))

            path.move(to: CGPoint(x: x1, y: rect.minY + h * 0.34))
            path.addCurve(
                to: CGPoint(x: x2, y: rect.minY + h * 0.56),
                control1: CGPoint(x: x2, y: rect.minY + h * 0.34),
                control2: CGPoint(x: x2, y: rect.minY + h * 0.44)
            )
            path.addLine(to: CGPoint(x: x2, y: rect.minY + h * 0.84))

            path.move(to: CGPoint(x: x2, y: rect.minY + h * 0.62))
            path.addCurve(
                to: CGPoint(x: x3, y: rect.minY + h * 0.78),
                control1: CGPoint(x: x3, y: rect.minY + h * 0.62),
                control2: CGPoint(x: x3, y: rect.minY + h * 0.70)
            )
            return path
        }
    }

    private struct DotsShape: Shape {
        func path(in rect: CGRect) -> Path {
            let w = rect.width
            let h = rect.height
            let x1 = rect.minX + w * 0.26
            let x2 = rect.minX + w * 0.62
            let x3 = rect.minX + w * 0.80
            let r = min(w, h) * 0.105

            var path = Path()
            for pt in [
                CGPoint(x: x1, y: rect.minY + h * 0.22),
                CGPoint(x: x1, y: rect.minY + h * 0.52),
                CGPoint(x: x1, y: rect.minY + h * 0.80),
                CGPoint(x: x2, y: rect.minY + h * 0.56),
                CGPoint(x: x3, y: rect.minY + h * 0.79)
            ] {
                path.addEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            }
            return path
        }
    }
}

/// VS Code `codicon-repo` (repository book icon).
struct VSCodeRepoIcon: View {
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: "book.closed")
            .font(.system(size: size * 0.86, weight: .regular))
            .frame(width: size, height: size)
    }
}

/// VS Code `codicon-file-submodule` (submodule tray icon).
struct VSCodeSubmoduleIcon: View {
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: "tray")
            .font(.system(size: size * 0.84, weight: .regular))
            .frame(width: size, height: size)
    }
}

/// VS Code `codicon-git-commit` (circle with vertical ticks, for detached HEAD / submodules).
struct VSCodeCommitIcon: View {
    var size: CGFloat = 13
    var lineWidth: CGFloat = 1.25

    var body: some View {
        CommitShape()
            .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .frame(width: size, height: size)
    }

    private struct CommitShape: Shape {
        func path(in rect: CGRect) -> Path {
            let cx = rect.midX
            let cy = rect.midY
            let r = min(rect.width, rect.height) * 0.22

            var path = Path()
            path.move(to: CGPoint(x: cx, y: rect.minY + 1.5))
            path.addLine(to: CGPoint(x: cx, y: cy - r))
            path.move(to: CGPoint(x: cx, y: cy + r))
            path.addLine(to: CGPoint(x: cx, y: rect.maxY - 1.5))
            path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            return path
        }
    }
}

/// Official `vscode-icons` (13.0.0) manifest & SVG bitmap cache.
/// Loads `vsicons-icon-theme.json` + `icons/*.svg` from the app bundle (`Resources/vscode-icons`),
/// falling back to locally installed VS Code / Cursor `vscode-icons` extension if present.
/// Pre-rasterizes each requested SVG once into a crisp @2x `CGImage` + `NSImage` so both
/// AppKit (`FileExplorerCellView`) and SwiftUI (`GitSourceControlView`, `GitGraphView`)
/// render full-color icons at 120fps with zero per-frame SVG parsing or macOS 15 blanking.
@MainActor
final class VSCodeIconsRegistry {
    static let shared = VSCodeIconsRegistry()

    struct CachedIcon {
        let cgImage: CGImage
        let nsImage: NSImage
    }

    private struct Manifest {
        let iconsDirectory: URL
        let iconPaths: [String: String]         // defId -> "file_type_swift.svg"
        let defaultFile: String
        let defaultFolder: String
        let defaultFolderExpanded: String
        let fileNames: [String: String]         // lowercased
        let fileExtensions: [String: String]    // lowercased
        let folderNames: [String: String]       // lowercased
        let folderNamesExpanded: [String: String]
        let lightDefaultFile: String?
        let lightDefaultFolder: String?
        let lightDefaultFolderExpanded: String?
        let lightFileNames: [String: String]
        let lightFileExtensions: [String: String]
        let lightFolderNames: [String: String]
        let lightFolderNamesExpanded: [String: String]
    }

    private var didAttemptLoad = false
    private var manifest: Manifest?
    private var bitmapCache: [String: CachedIcon] = [:]
    private static let maxBitmapCacheEntries = 192

    @discardableResult
    func clearBitmapCache() -> Int {
        let count = bitmapCache.count
        bitmapCache.removeAll(keepingCapacity: false)
        return count
    }

    func icon(forFileName name: String, isLight: Bool) -> CachedIcon? {
        ensureLoaded()
        guard let manifest else { return nil }
        let defId = resolveFileDefId(name: name, isLight: isLight, manifest: manifest)
        return cachedBitmap(forDefId: defId, manifest: manifest)
    }

    func icon(forFolderName name: String, isExpanded: Bool, isLight: Bool) -> CachedIcon? {
        ensureLoaded()
        guard let manifest else { return nil }
        let defId = resolveFolderDefId(name: name, isExpanded: isExpanded, isLight: isLight, manifest: manifest)
        return cachedBitmap(forDefId: defId, manifest: manifest)
    }

    private func resolveFileDefId(name: String, isLight: Bool, manifest: Manifest) -> String {
        let lower = name.lowercased()

        // 1. Exact filename match (light override -> base, requiring non-empty icon path)
        if isLight, let id = manifest.lightFileNames[lower], manifest.iconPaths[id] != nil { return id }
        if let id = manifest.fileNames[lower], manifest.iconPaths[id] != nil { return id }

        // 2. Compound & single extension matches from longest suffix to shortest
        //    e.g. "foo.spec.ts" -> checks "spec.ts", then "ts".
        let dotParts = lower.split(separator: ".", omittingEmptySubsequences: false)
        if dotParts.count >= 2 {
            for i in 1..<dotParts.count {
                let candidate = dotParts[i...].joined(separator: ".")
                guard !candidate.isEmpty else { continue }
                if isLight, let id = manifest.lightFileExtensions[candidate], manifest.iconPaths[id] != nil { return id }
                if let id = manifest.fileExtensions[candidate], manifest.iconPaths[id] != nil { return id }
            }
        }

        if isLight, let id = manifest.lightDefaultFile, manifest.iconPaths[id] != nil { return id }
        return manifest.defaultFile
    }

    private func resolveFolderDefId(name: String, isExpanded: Bool, isLight: Bool, manifest: Manifest) -> String {
        // For compact folder labels like "Sources / Git" or "Sources/Git", match the last segment.
        let lastComponent = name
            .split(separator: "/")
            .last
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? name.lowercased()

        if isExpanded {
            if isLight, let id = manifest.lightFolderNamesExpanded[lastComponent], manifest.iconPaths[id] != nil { return id }
            if let id = manifest.folderNamesExpanded[lastComponent], manifest.iconPaths[id] != nil { return id }
            if isLight, let id = manifest.lightDefaultFolderExpanded, manifest.iconPaths[id] != nil { return id }
            return manifest.defaultFolderExpanded
        } else {
            if isLight, let id = manifest.lightFolderNames[lastComponent], manifest.iconPaths[id] != nil { return id }
            if let id = manifest.folderNames[lastComponent], manifest.iconPaths[id] != nil { return id }
            if isLight, let id = manifest.lightDefaultFolder, manifest.iconPaths[id] != nil { return id }
            return manifest.defaultFolder
        }
    }

    private func cachedBitmap(forDefId defId: String, manifest: Manifest) -> CachedIcon? {
        guard let svgFileName = manifest.iconPaths[defId] else { return nil }
        if let cached = bitmapCache[svgFileName] {
            return cached
        }
        let svgURL = manifest.iconsDirectory.appendingPathComponent(svgFileName)
        guard let rawImage = NSImage(contentsOf: svgURL) else { return nil }

        // Rasterize once to 16x16pt @2x (32x32 px) — exact 1:1 Retina backing
        // for 14-16pt sidebar/tab icons, cutting per-icon bitmap memory by 75%.
        let pointSize: CGFloat = 16
        let pixelSize = 32
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pointSize, height: pointSize)

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            NSColor.clear.setFill()
            NSRect(x: 0, y: 0, width: pointSize, height: pointSize).fill()
            rawImage.draw(
                in: NSRect(x: 0, y: 0, width: pointSize, height: pointSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            ctx.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()

        // Never poison the process-wide cache with a transient blank SVG draw
        // during an AppKit window/Space/appearance transition.
        guard Self.containsVisiblePixels(in: rep) else { return nil }
        guard let cgImage = rep.cgImage else { return nil }
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
        nsImage.isTemplate = false
        let entry = CachedIcon(cgImage: cgImage, nsImage: nsImage)
        if bitmapCache.count >= Self.maxBitmapCacheEntries {
            bitmapCache.removeAll(keepingCapacity: true)
        }
        bitmapCache[svgFileName] = entry
        return entry
    }

    private static func containsVisiblePixels(in rep: NSBitmapImageRep) -> Bool {
        guard let data = rep.bitmapData,
              !rep.isPlanar,
              rep.samplesPerPixel == 4,
              rep.bitsPerPixel == 32 else {
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.01 {
                        return true
                    }
                }
            }
            return false
        }
        let alphaOffset = rep.bitmapFormat.contains(.alphaFirst) ? 0 : 3
        let rowBytes = rep.bytesPerRow
        for y in 0..<rep.pixelsHigh {
            let row = data + y * rowBytes
            for x in 0..<rep.pixelsWide where row[x * 4 + alphaOffset] > 2 {
                return true
            }
        }
        return false
    }

    private func ensureLoaded() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        guard let (manifestURL, iconsDir) = locatePack() else { return }
        autoreleasepool {
            guard let data = try? Data(contentsOf: manifestURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            var iconPaths: [String: String] = [:]
            if let defs = json["iconDefinitions"] as? [String: Any] {
                iconPaths.reserveCapacity(defs.count)
                for (key, value) in defs {
                    if let dict = value as? [String: Any],
                       let rawPath = dict["iconPath"] as? String {
                        let fileName = (rawPath as NSString).lastPathComponent
                        if !fileName.isEmpty {
                            iconPaths[key] = fileName
                        }
                    }
                }
            }

            func lowerMap(_ dict: Any?) -> [String: String] {
                guard let raw = dict as? [String: String] else { return [:] }
                var out: [String: String] = [:]
                out.reserveCapacity(raw.count)
                for (k, v) in raw {
                    out[k.lowercased()] = v
                }
                return out
            }

            let light = json["light"] as? [String: Any]
            manifest = Manifest(
                iconsDirectory: iconsDir,
                iconPaths: iconPaths,
                defaultFile: (json["file"] as? String) ?? "_file",
                defaultFolder: (json["folder"] as? String) ?? "_folder",
                defaultFolderExpanded: (json["folderExpanded"] as? String) ?? "_folder_open",
                fileNames: lowerMap(json["fileNames"]),
                fileExtensions: lowerMap(json["fileExtensions"]),
                folderNames: lowerMap(json["folderNames"]),
                folderNamesExpanded: lowerMap(json["folderNamesExpanded"]),
                lightDefaultFile: light?["file"] as? String,
                lightDefaultFolder: light?["folder"] as? String,
                lightDefaultFolderExpanded: light?["folderExpanded"] as? String,
                lightFileNames: lowerMap(light?["fileNames"]),
                lightFileExtensions: lowerMap(light?["fileExtensions"]),
                lightFolderNames: lowerMap(light?["folderNames"]),
                lightFolderNamesExpanded: lowerMap(light?["folderNamesExpanded"])
            )
        }
    }

    private func locatePack() -> (manifestURL: URL, iconsDir: URL)? {
        let fm = FileManager.default

        // 1. Prefer bundled Resources/vscode-icons inside the app bundle.
        if let bundledRoot = Bundle.main.resourceURL?.appendingPathComponent("vscode-icons", isDirectory: true) {
            let manifestURL = bundledRoot.appendingPathComponent("vsicons-icon-theme.json")
            let iconsDir = bundledRoot.appendingPathComponent("icons", isDirectory: true)
            if fm.fileExists(atPath: manifestURL.path) && fm.fileExists(atPath: iconsDir.path) {
                return (manifestURL, iconsDir)
            }
        }

        // 2. Fallback to locally installed VS Code / Cursor vscode-icons extension.
        let home = fm.homeDirectoryForCurrentUser
        for extBase in [
            home.appendingPathComponent(".vscode/extensions", isDirectory: true),
            home.appendingPathComponent(".cursor/extensions", isDirectory: true)
        ] {
            guard let items = try? fm.contentsOfDirectory(at: extBase, includingPropertiesForKeys: nil) else {
                continue
            }
            let candidates = items
                .filter { $0.lastPathComponent.hasPrefix("vscode-icons-team.vscode-icons-") }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            for dir in candidates {
                let manifestURL = dir.appendingPathComponent("dist/src/vsicons-icon-theme.json")
                let iconsDir = dir.appendingPathComponent("icons", isDirectory: true)
                if fm.fileExists(atPath: manifestURL.path) && fm.fileExists(atPath: iconsDir.path) {
                    return (manifestURL, iconsDir)
                }
            }
        }
        return nil
    }
}

/// Process-wide weak-reference hub that repaints AppKit-hosted VS Code bitmap
/// icon views when returning from another app, Space, or window.
@MainActor
private final class VSCodeHostedBitmapIconBroadcaster {
    static let shared = VSCodeHostedBitmapIconBroadcaster()

    private let views = NSHashTable<VSCodeHostedBitmapIconView>.weakObjects()
    private var isInstalled = false

    private init() {}

    func register(_ view: VSCodeHostedBitmapIconView) {
        installObserversIfNeeded()
        views.add(view)
    }

    func unregister(_ view: VSCodeHostedBitmapIconView) {
        views.remove(view)
    }

    private func installObserversIfNeeded() {
        guard !isInstalled else { return }
        isInstalled = true

        let defaultCenter = NotificationCenter.default
        defaultCenter.addObserver(
            self,
            selector: #selector(handleAppOrSpaceActivation(_:)),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        defaultCenter.addObserver(
            self,
            selector: #selector(handleWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAppOrSpaceActivation(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    @objc private func handleAppOrSpaceActivation(_ notification: Notification) {
        _ = notification
        for view in views.allObjects where view.window != nil {
            view.needsDisplay = true
        }
    }

    @objc private func handleWindowDidBecomeKey(_ notification: Notification) {
        let targetWindow = notification.object as? NSWindow
        for view in views.allObjects {
            guard let viewWindow = view.window else { continue }
            if targetWindow == nil || viewWindow === targetWindow {
                view.needsDisplay = true
            }
        }
    }
}

/// Lightweight AppKit view that draws a pre-rasterized `CGImage` directly into
/// `CGContext`, avoiding SwiftUI's macOS 15 raster `Image` texture purging when
/// switching apps or Spaces.
@MainActor
private final class VSCodeHostedBitmapIconView: NSView {
    var cgImage: CGImage? {
        didSet {
            guard cgImage !== oldValue else { return }
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            VSCodeHostedBitmapIconBroadcaster.shared.register(self)
            needsDisplay = true
        } else {
            VSCodeHostedBitmapIconBroadcaster.shared.unregister(self)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cgImage,
              let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }
        let side = min(bounds.width, bounds.height)
        let drawRect = CGRect(
            x: bounds.midX - side / 2,
            y: bounds.midY - side / 2,
            width: side,
            height: side
        )
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: drawRect)
        ctx.restoreGState()
    }
}

private struct VSCodeHostedBitmapIcon: NSViewRepresentable {
    let cgImage: CGImage
    let size: CGFloat

    func makeNSView(context: Context) -> VSCodeHostedBitmapIconView {
        let view = VSCodeHostedBitmapIconView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.cgImage = cgImage
        return view
    }

    func updateNSView(_ nsView: VSCodeHostedBitmapIconView, context: Context) {
        nsView.cgImage = cgImage
    }
}

/// Renders an SF Symbol in right-sidebar SwiftUI panels through the AppKit-hosted
/// `CmuxSystemSymbolImage` path so symbols never drop out on macOS 15 when
/// returning from another app or Space.
struct VSCodeSidebarSymbolIcon: View {
    let systemName: String
    let size: CGFloat
    var weight: Font.Weight = .regular
    var tint: Color = .secondary
    var sidebarScale: CGFloat? = nil
    var appliesGlobalFontMagnification: Bool = true

    var body: some View {
        let scaledPointSize = max(1, size * (sidebarScale ?? 1.0))
        CmuxSystemSymbolImage(
            systemName: systemName,
            pointSize: scaledPointSize,
            weight: weight,
            tint: tint,
            appliesGlobalFontMagnification: appliesGlobalFontMagnification
        )
    }
}

/// Renders official `vscode-icons` file icons via AppKit-hosted pre-rasterized
/// @2x `CGImage` (with AppKit-hosted SF Symbol fallback if unavailable).
struct VSCodeFileIconView: View {
    let fileName: String
    var size: CGFloat = 15

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let boxSize = max(14, ceil(size))
        if let icon = VSCodeIconsRegistry.shared.icon(forFileName: fileName, isLight: colorScheme == .light) {
            VSCodeHostedBitmapIcon(cgImage: icon.cgImage, size: boxSize)
                .frame(width: boxSize, height: boxSize)
                .accessibilityHidden(true)
        } else {
            let spec = FileExplorerIconResolver.resolveSpec(
                name: fileName,
                isDirectory: false,
                isExpanded: false,
                style: .highDensity
            )
            let tintColor: Color = spec.tintColor.map { Color(nsColor: $0) } ?? .secondary
            CmuxSystemSymbolImage(
                systemName: spec.symbolName,
                pointSize: max(11, size - 2),
                weight: .regular,
                tint: tintColor
            )
            .frame(width: boxSize, height: boxSize, alignment: .center)
        }
    }
}

/// Renders official `vscode-icons` folder icons (closed & expanded, including special
/// folders like `Sources`, `Tests`, `scripts`, `docs`, `CLI`, `Resources`, `.github`, etc.).
struct VSCodeFolderIconView: View {
    let folderName: String
    let isExpanded: Bool
    var size: CGFloat = 15

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let boxSize = max(14, ceil(size))
        if let icon = VSCodeIconsRegistry.shared.icon(
            forFolderName: folderName,
            isExpanded: isExpanded,
            isLight: colorScheme == .light
        ) {
            VSCodeHostedBitmapIcon(cgImage: icon.cgImage, size: boxSize)
                .frame(width: boxSize, height: boxSize)
                .accessibilityHidden(true)
        } else {
            CmuxSystemSymbolImage(
                systemName: isExpanded ? "folder" : "folder.fill",
                pointSize: max(11, size - 2),
                weight: .regular,
                tint: .secondary
            )
            .frame(width: boxSize, height: boxSize, alignment: .center)
        }
    }
}

/// Lightweight native AppKit NSMenu popup wrapper for SwiftUI labels.
/// Avoids macOS SwiftUI `Menu` stripping custom borders, shapes, and HStack layouts.
struct VSCodePopupMenuItem: Sendable {
    let title: String
    let isSelected: Bool
    let isSectionHeader: Bool
    let isSeparator: Bool
    let action: @MainActor @Sendable () -> Void

    static func item(_ title: String, isSelected: Bool = false, action: @escaping @MainActor @Sendable () -> Void) -> VSCodePopupMenuItem {
        VSCodePopupMenuItem(title: title, isSelected: isSelected, isSectionHeader: false, isSeparator: false, action: action)
    }

    static func header(_ title: String) -> VSCodePopupMenuItem {
        VSCodePopupMenuItem(title: title, isSelected: false, isSectionHeader: true, isSeparator: false, action: {})
    }

    static var separator: VSCodePopupMenuItem {
        VSCodePopupMenuItem(title: "", isSelected: false, isSectionHeader: false, isSeparator: true, action: {})
    }
}

struct VSCodePopupMenuButton<Label: View>: View {
    let items: () -> [VSCodePopupMenuItem]
    @ViewBuilder let label: () -> Label

    @State private var anchorView: NSView?
    @State private var isHovered = false
    @State private var didPushCursor = false

    var body: some View {
        Button {
            presentMenu()
        } label: {
            label()
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                )
                .background(PopupAnchorView(anchorView: $anchorView))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
            updateCursor(hovering)
        }
        .onDisappear {
            updateCursor(false)
        }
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

    private func presentMenu() {
        guard let view = anchorView else { return }
        let menu = NSMenu()
        let runner = PopupMenuActionRunner()
        for entry in items() {
            if entry.isSeparator {
                menu.addItem(.separator())
            } else if entry.isSectionHeader {
                let headerItem = NSMenuItem.sectionHeader(title: entry.title)
                menu.addItem(headerItem)
            } else {
                let menuItem = NSMenuItem(
                    title: entry.title,
                    action: #selector(PopupMenuActionRunner.invoke(_:)),
                    keyEquivalent: ""
                )
                menuItem.state = entry.isSelected ? .on : .off
                menuItem.target = runner
                menuItem.representedObject = PopupMenuActionBox(action: entry.action)
                menu.addItem(menuItem)
            }
        }
        // Keep runner alive for the synchronous duration of popUp.
        withExtendedLifetime(runner) {
            let point = NSPoint(x: 0, y: view.bounds.height + 2)
            _ = menu.popUp(positioning: nil, at: point, in: view)
        }
    }

    private struct PopupAnchorView: NSViewRepresentable {
        @Binding var anchorView: NSView?

        func makeNSView(context: Context) -> NSView {
            let v = FlippedAnchorNSView()
            DispatchQueue.main.async { anchorView = v }
            return v
        }

        func updateNSView(_ nsView: NSView, context: Context) {
            if anchorView !== nsView {
                DispatchQueue.main.async { anchorView = nsView }
            }
        }
    }

    private final class FlippedAnchorNSView: NSView {
        override var isFlipped: Bool { true }
    }
}

private final class PopupMenuActionBox: NSObject {
    let action: @MainActor @Sendable () -> Void
    init(action: @escaping @MainActor @Sendable () -> Void) {
        self.action = action
    }
}

private final class PopupMenuActionRunner: NSObject {
    @objc func invoke(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? PopupMenuActionBox else { return }
        let action = box.action
        Task { @MainActor in
            action()
        }
    }
}

/// Reusable VS Code-style icon/toolbar button with smooth hover highlight,
/// press feedback, and pointing-hand cursor.
struct VSCodeIconButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 4
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        VSCodeIconButtonBody(
            configuration: configuration,
            cornerRadius: cornerRadius,
            isActive: isActive
        )
    }

    private struct VSCodeIconButtonBody: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let isActive: Bool
        @State private var isHovered = false
        @State private var didPushCursor = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .opacity(isEnabled ? (isActive || isHovered || configuration.isPressed ? 1.0 : 0.80) : 0.38)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .stroke(borderColor, lineWidth: 1)
                )
                .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
                .animation(.easeOut(duration: 0.11), value: isHovered)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
                .onHover { hovering in
                    isHovered = hovering
                    updateCursor(hovering && isEnabled)
                }
                .onDisappear {
                    updateCursor(false)
                }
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

        private var backgroundColor: Color {
            guard isEnabled else { return .clear }
            if isActive {
                if configuration.isPressed { return Color.accentColor.opacity(0.32) }
                if isHovered { return Color.accentColor.opacity(0.24) }
                return Color.accentColor.opacity(0.16)
            }
            if configuration.isPressed { return Color.primary.opacity(0.16) }
            if isHovered { return Color.primary.opacity(0.10) }
            return .clear
        }

        private var borderColor: Color {
            guard isEnabled else { return .clear }
            if isActive {
                return Color.accentColor.opacity(isHovered ? 0.78 : 0.50)
            }
            return isHovered ? Color.primary.opacity(0.10) : .clear
        }
    }
}

/// Adds pointing-hand cursor and smooth hover animation to interactive rows and links.
struct VSCodePointingHandHoverModifier: ViewModifier {
    var onHoverChange: ((Bool) -> Void)?
    @State private var didPushCursor = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                updateCursor(hovering)
                onHoverChange?(hovering)
            }
            .onDisappear {
                updateCursor(false)
            }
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

extension View {
    func vscodePointingHandHover(_ onChange: ((Bool) -> Void)? = nil) -> some View {
        modifier(VSCodePointingHandHoverModifier(onHoverChange: onChange))
    }
}

/// VS Code Accent Blue (`#007ACC`) and status colors matched to VS Code Light & Dark themes.
enum VSCodeGitPalette {
    static let primaryBlue = Color(red: 0.0, green: 0.478, blue: 0.80)       // #007ACC
    static let primaryBlueHover = Color(red: 0.0, green: 0.40, blue: 0.72)   // #0066B8
    static let badgeBlue = Color(red: 0.0, green: 0.478, blue: 0.80)         // #007ACC

    static func statusColor(for code: GitPorcelainCode, scheme: ColorScheme) -> Color {
        switch code {
        case .none:
            return .secondary
        case .modified, .typeChanged:
            return scheme == .dark
                ? Color(red: 0.89, green: 0.75, blue: 0.55) // #E2C08D
                : Color(red: 0.62, green: 0.43, blue: 0.06) // #9E6E0F (VS Code Light M)
        case .added, .untracked:
            return scheme == .dark
                ? Color(red: 0.45, green: 0.79, blue: 0.57) // #73C991
                : Color(red: 0.34, green: 0.53, blue: 0.14) // #588724 (VS Code Light U/A)
        case .deleted:
            return scheme == .dark
                ? Color(red: 0.94, green: 0.38, blue: 0.38) // #F14C4C
                : Color(red: 0.68, green: 0.20, blue: 0.18) // #AD322D
        case .renamed, .copied:
            return scheme == .dark
                ? Color(red: 0.45, green: 0.75, blue: 0.96)
                : Color(red: 0.0, green: 0.48, blue: 0.80)
        case .updatedButUnmerged:
            return scheme == .dark
                ? Color(red: 0.95, green: 0.55, blue: 0.25)
                : Color(red: 0.80, green: 0.35, blue: 0.08)
        }
    }
}
