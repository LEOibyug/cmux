import AppKit
import CmuxFoundation
import CmuxTerminal
import GhosttyKit

/// A row starts with one *cell*, not eleven: the ten supplementary variation
/// selectors belong to the braille blank's grapheme in Ghostty's backing grid.
enum TerminalMathMarker {
    nonisolated static let blank: Unicode.Scalar = "\u{2800}"

    nonisolated static func read(
        _ scalars: String.UnicodeScalarView,
        at start: String.Index
    ) -> (id: UInt32, row: Int, end: String.Index)? {
        guard start < scalars.endIndex, scalars[start] == blank else { return nil }
        var end = scalars.index(after: start)
        var bits: UInt64 = 0
        for _ in 0..<10 {
            guard end < scalars.endIndex else { return nil }
            let scalar = scalars[end].value
            guard (0xE0100...0xE010F).contains(scalar) else { return nil }
            bits = (bits << 4) | UInt64(scalar - 0xE0100)
            scalars.formIndex(after: &end)
        }
        let id = UInt32(bits >> 8)
        return id == 0 ? nil : (id, Int(bits & 255), end)
    }

    nonisolated static func replacingAnchors(
        in text: String,
        lookup: (UInt32) -> (tex: String, display: Bool, columns: Int)?
    ) -> String {
        let scalars = text.unicodeScalars
        guard var cursor = scalars.firstIndex(of: blank) else { return text }
        var copyFrom = scalars.startIndex
        var previous: (id: UInt32, row: Int)?
        var result = ""
        while cursor < scalars.endIndex {
            guard let marker = read(scalars, at: cursor), let formula = lookup(marker.id) else {
                scalars.formIndex(after: &cursor)
                continue
            }
            let gap = scalars[copyFrom..<cursor]
            let continuation = formula.display && previous?.id == marker.id && marker.row == (previous?.row ?? -2) + 1
            // Only collapse the whitespace introduced by stacking rows. Preserve
            // every other selected character (including terminal UI decorations).
            if !continuation || !gap.allSatisfy({ $0.properties.isWhitespace }) {
                result.unicodeScalars.append(contentsOf: gap)
            }
            if !continuation {
                let delimiter = formula.display ? "$$" : "$"
                result += delimiter + formula.tex + delimiter
            }
            previous = (marker.id, marker.row)
            cursor = marker.end
            for _ in 1..<max(1, formula.columns) {
                guard cursor < scalars.endIndex, scalars[cursor] == blank else { break }
                let next = scalars.index(after: cursor)
                // A clipped/overwritten reservation can meet the next anchor.
                if next < scalars.endIndex, (0xE0100...0xE010F).contains(scalars[next].value) { break }
                cursor = next
            }
            copyFrom = cursor
        }
        guard previous != nil else { return text }
        result.unicodeScalars.append(contentsOf: scalars[copyFrom...])
        return result
    }
}

/// The native grid export isolates every grapheme-bearing cell into its own
/// span, with Ghostty's physical column. No Swift/host width estimates, even
/// after CJK, emoji, soft wrap, or a move into scrollback.
@MainActor
final class TerminalMathPresentation: NSView {
    private struct Grid: Decodable {
        struct Span: Decodable {
            let row: Int
            let column: Int
            let style_id: Int
            let cell_width: Int
            let text: String
        }
        struct Style: Decodable {
            let foreground: String
            let background: String
            let inverse: Bool
            let faint: Bool
            let invisible: Bool
        }
        let styles: [Style] // Ghostty assigns sequential style IDs starting at zero.
        let row_spans: [Span]
        let columns: Int
    }

    private struct Strip {
        let marker: String
        let image: CGImage?
        let color: NSColor
        let anchorBackground: NSColor?
        let ink: CGRect
        let clip: CGRect
    }

    private var strips: [Strip] = []
    private var geometry: (columns: Int, left: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat)?
    private var outputTask: Task<Void, Never>?
    private var scheduled = false
    private var settleTask: Task<Void, Never>?
    private var releaseFrameDemand: (() -> Void)?
    private let surfaceID: UUID

    init(host: GhosttyNSView, surfaceID: UUID) {
        self.surfaceID = surfaceID
        super.init(frame: host.bounds)
        // Keep the native text and our transparent overlay on separate backing layers.
        wantsLayer = true
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        host.addSubview(self, positioned: .below, relativeTo: host.predictionOverlayView)
        let updates = TerminalOutputUpdateHub.shared.outputUpdates(surfaceID: surfaceID)
        outputTask = Task { @MainActor [weak self, weak host] in
            for await _ in updates {
                guard let self, let host, !Task.isCancelled else { return }
                // The tee precedes Ghostty's parser. Read after coalescing, and
                // once more on the next native frame if the parser was still busy.
                if self.releaseFrameDemand == nil { self.releaseFrameDemand = host.retainLocalRenderedFrameNotifications() }
                self.invalidateGrid()
                self.scheduleSettledRead()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .ghosttyConfigDidReload, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(surfaceThemeChanged(_:)), name: .ghosttySurfaceThemeDidChange, object: nil)
        invalidateGrid()
    }

    required init?(coder: NSCoder) { return nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }

    func stop() {
        outputTask?.cancel()
        outputTask = nil
        settleTask?.cancel()
        settleTask = nil
        releaseFrameDemand?()
        releaseFrameDemand = nil
        removeFromSuperview()
    }

    deinit { outputTask?.cancel(); settleTask?.cancel() }

    /// The PTY tee fires before parsing; a drawable can also belong to the preceding
    /// output batch. Capture the settled grid once after the last burst, not on idle frames.
    private func scheduleSettledRead() {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            self?.invalidateGrid()
        }
    }

    @objc nonisolated private func themeChanged() {
        DispatchQueue.main.async { [weak self] in self?.invalidateGrid() }
    }

    @objc nonisolated private func surfaceThemeChanged(_ note: Notification) {
        guard let id = note.object as? UUID else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.surfaceID == id else { return }
            self.invalidateGrid()
        }
    }

    func renderedFrame() {
        guard let releaseFrameDemand else { return }
        releaseFrameDemand()
        self.releaseFrameDemand = nil
        invalidateGrid()
    }

    func invalidateGrid() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
            guard let self, self.scheduled else { return }
            self.refresh()
        }
    }

    func refresh() {
        scheduled = false
        strips.removeAll(keepingCapacity: true)
        geometry = nil
        needsDisplay = true
        guard let host = superview as? GhosttyNSView, let model = host.terminalSurface,
              model.id == surfaceID, let surface = model.surface, window != nil,
              !isHiddenOrHasHiddenAncestor else { return }
        var m = ghostty_surface_grid_metrics_s()
        guard ghostty_surface_grid_metrics(surface, &m), m.rows > 0, m.columns > 0,
              m.cell_width > 0, m.cell_height > 0 else { return }
        // No history, active-screen replay, theme payload, or intermediate plain
        // rows. Decode while the exported buffer still owns its bytes.
        let native = ghostty_surface_render_grid_json_v2(surface, "math", 4, 0, 0, false, false)
        defer { ghostty_string_free(native) }
        guard let ptr = native.ptr, native.len > 0 else { return }
        let bytes = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: Int(native.len), deallocator: .none)
        guard let grid = try? JSONDecoder().decode(Grid.self, from: bytes), grid.columns == Int(m.columns) else { return }
        geometry = (grid.columns, m.padding_left, m.padding_top, m.cell_width, m.cell_height)
        for (index, span) in grid.row_spans.enumerated() where span.cell_width == 1 {
            let chars = span.text.unicodeScalars
            guard let marker = TerminalMathMarker.read(chars, at: chars.startIndex), marker.end == chars.endIndex,
                  grid.styles.indices.contains(span.style_id),
                  let formula = TerminalMathStore.shared.formula(surfaceID: surfaceID, id: marker.id),
                  marker.row < formula.rows else { continue }
            let style = grid.styles[span.style_id]
            guard !style.invisible, let fg = NSColor(hex: style.inverse ? style.background : style.foreground) else { continue }
            let color = style.faint ? fg.withAlphaComponent(0.5) : fg
            let background = NSColor(hex: style.inverse ? style.foreground : style.background)
            // Never paint over cells that were clipped or overwritten. If a
            // reservation soft-wraps, continue the ink on the next physical row.
            var reserved = 1
            var nextSpan = index + 1
            let start = span.row * grid.columns + span.column
            while reserved < formula.columns, nextSpan < grid.row_spans.count {
                let next = grid.row_spans[nextSpan]
                guard next.row * grid.columns + next.column == start + reserved else { break }
                let limit = min(next.cell_width, formula.columns - reserved)
                var count = 0
                for c in next.text.unicodeScalars.prefix(limit) {
                    guard c == TerminalMathMarker.blank else { break }
                    count += 1
                }
                // Even another marker begins with a blank; it owns its own cell.
                if next.cell_width == 1 && next.text.unicodeScalars.count != 1 { break }
                reserved += count
                guard count == next.cell_width else { break }
                nextSpan += 1
            }
            var drawn = 0
            while drawn < reserved {
                let cell = start + drawn
                let row = cell / grid.columns, col = cell % grid.columns
                let length = min(reserved - drawn, grid.columns - col)
                let bottom = bounds.height - m.padding_top - Double(row + 1) * m.cell_height
                let left = m.padding_left + Double(col) * m.cell_width
                let clip = CGRect(x: left, y: bottom, width: Double(length) * m.cell_width, height: m.cell_height)
                let ink = CGRect(
                    x: left + ((Double(formula.columns) - formula.cellWidthFraction) * 0.5 - Double(drawn)) * m.cell_width,
                    y: bottom + (Double(marker.row + 1) - (Double(formula.rows) + formula.cellHeightFraction) * 0.5) * m.cell_height,
                    width: formula.cellWidthFraction * m.cell_width,
                    height: formula.cellHeightFraction * m.cell_height
                )
                strips.append(Strip(marker: span.text, image: formula.image, color: color,
                                    anchorBackground: drawn == 0 ? background : nil, ink: ink, clip: clip))
                drawn += length
            }
        }
    }

    func anchor(at point: CGPoint) -> String? {
        strips.first { $0.clip.contains(point) }?.marker
    }

    /// A drag can start midway through the blank cells of a formula. Recover
    /// that missing first marker using Ghostty's viewport-relative selection
    /// origin. The remainder goes through the same decoder as full selections.
    func prefixForPartialSelection(_ selection: GhosttyNSView.SelectionSnapshot, text: String) -> String? {
        guard text.unicodeScalars.first == TerminalMathMarker.blank,
              TerminalMathMarker.read(text.unicodeScalars, at: text.startIndex) == nil,
              selection.string.unicodeScalars.first == TerminalMathMarker.blank,
              selection.topLeft.x >= 0, let geometry else { return nil }
        let cell = selection.range.location
        let point = CGPoint(x: geometry.left + (CGFloat(cell % geometry.columns) + 0.5) * geometry.width,
                            y: bounds.height - geometry.top - (CGFloat(cell / geometry.columns) + 0.5) * geometry.height)
        return anchor(at: point)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for strip in strips where strip.clip.intersects(dirtyRect) {
            guard let image = strip.image else { continue }
            context.saveGState()
            context.clip(to: strip.clip)
            // Some fonts show a replacement glyph for the marker's variation selectors.
            // Only the first cell is an anchor; leave the rest of the row transparent.
            if let bg = strip.anchorBackground, let geometry {
                context.setFillColor(bg.cgColor)
                context.fill(CGRect(origin: strip.clip.origin, size: CGSize(width: geometry.width, height: strip.clip.height)))
            }
            context.clip(to: strip.ink, mask: image)
            context.setFillColor(strip.color.cgColor)
            context.fill(strip.ink)
            context.restoreGState()
        }
    }
}
