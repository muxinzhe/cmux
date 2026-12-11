public import Foundation
public import GhosttyKit

/// Minimal render-grid snapshot decoded from `ghostty_surface_render_grid_json_v2`.
public struct MobileTerminalRenderGridFrame: Codable, Equatable, Sendable {
    public enum Anchor: String, Codable, Equatable, Sendable {
        case viewport
        case screen
    }

    public struct ModeSetting: Codable, Equatable, Sendable {
        public var code: Int
        public var ansi: Bool
        public var on: Bool

        public init(code: Int, ansi: Bool = false, on: Bool) {
            self.code = code
            self.ansi = ansi
            self.on = on
        }
    }

    public struct Cursor: Codable, Equatable, Sendable {
        public var row: Int
        public var column: Int
        public var visible: Bool

        public init(row: Int, column: Int, visible: Bool = true) {
            self.row = row
            self.column = column
            self.visible = visible
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.row = try container.decode(Int.self, forKey: .row)
            self.column = try container.decode(Int.self, forKey: .column)
            self.visible = try container.decodeIfPresent(Bool.self, forKey: .visible) ?? true
        }
    }

    public struct Style: Codable, Equatable, Sendable {
        public static let `default` = Style(id: 0)

        public var id: Int
        public var faint: Bool

        public init(id: Int, faint: Bool = false) {
            self.id = id
            self.faint = faint
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decode(Int.self, forKey: .id)
            self.faint = try container.decodeIfPresent(Bool.self, forKey: .faint) ?? false
        }
    }

    public struct RowSpan: Codable, Equatable, Sendable {
        public var row: Int
        public var column: Int
        public var styleID: Int
        public var text: String

        public init(row: Int, column: Int, styleID: Int = 0, text: String) {
            self.row = row
            self.column = column
            self.styleID = styleID
            self.text = text
        }

        enum CodingKeys: String, CodingKey {
            case row
            case column
            case styleID = "style_id"
            case text
        }
    }

    public var renderEpoch: String
    public var renderRevision: UInt64
    public var columns: Int
    public var rows: Int
    public var cursor: Cursor?
    public var styles: [Style]
    public var rowSpans: [RowSpan]
    public var modes: [ModeSetting]
    public var terminalForeground: String?
    public var terminalBackground: String?

    enum CodingKeys: String, CodingKey {
        case renderEpoch = "render_epoch"
        case renderRevision = "render_revision"
        case columns
        case rows
        case cursor
        case styles
        case rowSpans = "row_spans"
        case modes
        case terminalForeground = "terminal_foreground"
        case terminalBackground = "terminal_background"
    }

    public init(
        renderEpoch: String = "",
        renderRevision: UInt64 = 0,
        columns: Int,
        rows: Int,
        cursor: Cursor? = nil,
        styles: [Style] = [.default],
        rowSpans: [RowSpan] = [],
        modes: [ModeSetting] = [],
        terminalForeground: String? = nil,
        terminalBackground: String? = nil
    ) {
        self.renderEpoch = renderEpoch
        self.renderRevision = renderRevision
        self.columns = columns
        self.rows = rows
        self.cursor = cursor
        self.styles = styles.isEmpty ? [.default] : styles
        self.rowSpans = rowSpans
        self.modes = modes
        self.terminalForeground = terminalForeground
        self.terminalBackground = terminalBackground
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.renderEpoch = try c.decodeIfPresent(String.self, forKey: .renderEpoch) ?? ""
        self.renderRevision = try c.decodeIfPresent(UInt64.self, forKey: .renderRevision) ?? 0
        self.columns = try c.decode(Int.self, forKey: .columns)
        self.rows = try c.decode(Int.self, forKey: .rows)
        self.cursor = try c.decodeIfPresent(Cursor.self, forKey: .cursor)
        self.styles = try c.decodeIfPresent([Style].self, forKey: .styles) ?? [.default]
        self.rowSpans = try c.decodeIfPresent([RowSpan].self, forKey: .rowSpans) ?? []
        self.modes = try c.decodeIfPresent([ModeSetting].self, forKey: .modes) ?? []
        self.terminalForeground = try c.decodeIfPresent(String.self, forKey: .terminalForeground)
        self.terminalBackground = try c.decodeIfPresent(String.self, forKey: .terminalBackground)
    }

    public func plainRows() -> [String] {
        var byRow = Array(repeating: [RowSpan](), count: max(rows, 0))
        for span in rowSpans where span.row >= 0 && span.row < byRow.count {
            byRow[span.row].append(span)
        }
        return byRow.map { spans in
            spans.sorted { $0.column < $1.column }.reduce(into: "") { line, span in
                let pad = span.column - line.count
                if pad > 0 { line += String(repeating: " ", count: pad) }
                line += span.text
            }
        }
    }

    public func filteredRows(_ includedRows: Set<Int>, full: Bool) -> MobileTerminalRenderGridFrame {
        var copy = self
        copy.rowSpans = rowSpans.filter { includedRows.contains($0.row) }
        if !full {
            copy.terminalForeground = nil
            copy.terminalBackground = nil
        }
        return copy
    }
}

// MARK: - Paired-iPhone (mobile) input and grid export

extension TerminalSurface {
    /// Forward a mobile scroll gesture to this real surface. libghostty does the
    /// mode-correct thing: a normal screen moves the viewport into scrollback;
    /// an alt screen with mouse reporting encodes mouse-wheel to the PTY for the
    /// program (vim/less/htop). `col`/`row` is the grid cell under the finger so
    /// the alt-screen wheel reports at the right cell. Runs on the main actor
    /// like the desktop's own scroll path.
    @MainActor
    public func mobileScroll(deltaLines: Double, col: Int, row: Int) {
        guard deltaLines != 0 else { return }
        didReceiveExplicitInput()
        mobileScrollAfterInputNotification(
            deltaLines: deltaLines,
            col: col,
            row: row
        )
    }

    @MainActor
    private func mobileScrollAfterInputNotification(
        deltaLines: Double,
        col: Int,
        row: Int
    ) {
        if deferInputDuringRuntimeClipboardRead(
            estimatedBytes: MemoryLayout<Double>.size
                + (2 * MemoryLayout<Int>.size),
            replay: { [weak self] in
                self?.mobileScrollAfterInputNotification(
                    deltaLines: deltaLines,
                    col: col,
                    row: row
                )
            }
        ) {
            return
        }
        guard let surface = liveSurfaceForGhosttyAccess(reason: "mobileScroll") else { return }
        let size = ghostty_surface_size(surface)
        // The surface is sized in backing pixels; `ghostty_surface_mouse_pos`
        // wants points, so divide the cell size by the content scale.
        let scale = max(Double(lastXScale), 1)
        let cellWidthPt = Double(size.cell_width_px) / scale
        let cellHeightPt = Double(size.cell_height_px) / scale
        let posX = (Double(col) + 0.5) * cellWidthPt
        let posY = (Double(row) + 0.5) * cellHeightPt
        ghostty_surface_mouse_pos(surface, posX, posY, GHOSTTY_MODS_NONE)
        ghostty_surface_mouse_scroll(surface, 0, deltaLines, 0)
        didAcceptExplicitInput()
    }

    /// Forward a mobile tap to this real surface as a left mouse click at the
    /// given grid cell. libghostty does the mode-correct thing: a program with
    /// mouse reporting (alt-screen TUIs like lazygit/htop/fzf) gets an encoded
    /// click report to its PTY; a normal screen treats it as an empty selection,
    /// which is harmless. `col`/`row` is the grid cell under the finger. Runs on
    /// the main actor like the desktop's own click path.
    @MainActor
    public func mobileClick(col: Int, row: Int) {
        didReceiveExplicitInput()
        mobileClickAfterInputNotification(col: col, row: row)
    }

    @MainActor
    private func mobileClickAfterInputNotification(col: Int, row: Int) {
        if deferInputDuringRuntimeClipboardRead(
            estimatedBytes: 2 * MemoryLayout<Int>.size,
            replay: { [weak self] in
                self?.mobileClickAfterInputNotification(col: col, row: row)
            }
        ) {
            return
        }
        guard let surface = liveSurfaceForGhosttyAccess(reason: "mobileClick") else { return }
        let clickRuntimeGeneration = runtimeSurfaceGeneration
        surfaceView.positionMobilePointer(
            on: surface,
            column: col,
            row: row,
            contentScale: lastXScale
        )
        withRuntimeClipboardPasteIntent {
            surfaceView.sendMobileMouseButton(
                GHOSTTY_MOUSE_PRESS,
                on: surface
            )
            guard runtimeSurfaceGeneration == clickRuntimeGeneration,
                  let releaseSurface = liveSurfaceForGhosttyAccess(
                    reason: "mobileClickRelease"
                  ) else {
                return
            }
            surfaceView.sendMobileMouseButton(
                GHOSTTY_MOUSE_RELEASE,
                on: releaseSurface
            )
        }
        didAcceptExplicitInput()
    }

    /// Exports the surface grid as a mobile render frame (optionally filtered
    /// to changed rows). Set `includeTheme` to `false` for ordinary live ticks
    /// after the caller has cached this surface's theme; replay and invalidation
    /// snapshots should retain the default complete theme payload. A `.screen`
    /// anchor exports the active area (independent of this surface's scroll
    /// position) for consumers that keep their own local viewport/scrollback.
    @MainActor
    public func mobileRenderGridFrame(
        stateSeq: UInt64,
        renderEpoch: String = "",
        renderRevision: UInt64 = 0,
        full: Bool = true,
        changedRows: Set<Int>? = nil,
        scrollbackLines: Int = 0,
        includeTheme: Bool = true,
        anchor: MobileTerminalRenderGridFrame.Anchor = .viewport
    ) -> (frame: MobileTerminalRenderGridFrame, rows: [String])? {
        guard let surface = liveSurfaceForGhosttyAccess(reason: "mobileRenderGrid") else { return nil }
        let surfaceID = id.uuidString
        let exported = surfaceID.withCString { ptr in
            ghostty_surface_render_grid_json_v2(
                surface,
                ptr,
                UInt(surfaceID.utf8.count),
                stateSeq,
                UInt(max(0, scrollbackLines)),
                includeTheme,
                anchor == .screen
            )
        }
        defer { ghostty_string_free(exported) }
        guard let ptr = exported.ptr, exported.len > 0 else { return nil }

        let data = Data(bytes: ptr, count: Int(exported.len))
        guard var fullFrame = try? JSONDecoder().decode(MobileTerminalRenderGridFrame.self, from: data) else {
            return nil
        }
        fullFrame.renderEpoch = renderEpoch
        fullFrame.renderRevision = renderRevision
        if fullFrame.modes.contains(where: { !$0.ansi && $0.code == 5 && $0.on }) {
            // Ghostty exports renderer-effective defaults. Keep the v1 outer
            // fields raw because older iOS clients replay DEC reverse separately.
            let foreground = fullFrame.terminalForeground
            fullFrame.terminalForeground = fullFrame.terminalBackground
            fullFrame.terminalBackground = foreground
        }
        let frame: MobileTerminalRenderGridFrame
        if full, changedRows == nil {
            frame = fullFrame
        } else {
            let includedRows = changedRows ?? Set(0..<fullFrame.rows)
            frame = fullFrame.filteredRows(includedRows, full: full)
        }
        return (frame, frame.plainRows())
    }
}
