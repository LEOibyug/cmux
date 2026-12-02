import CmuxControlSocket
import CmuxTerminal
import CoreGraphics
import Foundation
import GhosttyKit

@MainActor
final class TerminalMathStore {
    static let shared = TerminalMathStore()

    private struct Layout: Hashable, Sendable {
        let tex: String
        let display: Bool
        let width: Double // actual ink extent in terminal cells, not the rounded reservation
        let height: Double

        var columns: Int { max(1, Int(ceil(width))) }
        var rows: Int { max(1, Int(ceil(height))) }
    }

    private final class Entries {
        let generation: UInt64
        init(generation: UInt64) { self.generation = generation }
        var byID: [UInt32: Layout] = [:]
        var byLayout: [Layout: UInt32] = [:]
        var sourceBytes = 0
    }

    private let surfaces = NSMapTable<TerminalSurface, Entries>(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private let images = NSCache<NSString, CGImage>()
    private var pending: [String: Task<CGImage, Error>] = [:]

    private init() { images.totalCostLimit = 32 * 1024 * 1024 }

    private func raster(tex: String, display: Bool, key: String) async throws -> CGImage {
        if let cached = images.object(forKey: key as NSString) { return cached }
        if let task = pending[key] { return try await task.value }
        let task = Task { try await TerminalMathTypesetter.shared.render(tex: tex, display: display) }
        pending[key] = task
        defer { pending[key] = nil }
        let image = try await task.value
        images.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        return image
    }

    private func currentEntries(_ surface: TerminalSurface) -> Entries? {
        let entries = surfaces.object(forKey: surface)
        return entries?.generation == surface.runtimeSurfaceGeneration ? entries : nil
    }

    func source(for surface: TerminalSurface, id: UInt32) -> String? {
        guard let layout = currentEntries(surface)?.byID[id] else { return nil }
        return TerminalMathMarker.source(tex: layout.tex, display: layout.display)
    }

    typealias SourceDecoder = @Sendable (String) -> String

    /// Capture just the copy-on-write metadata, never a surface or bitmap, for off-main exports.
    func sourceDecoder(for surface: TerminalSurface) -> SourceDecoder? {
        guard let layouts = currentEntries(surface)?.byID else { return nil }
        return { text in
            TerminalMathMarker.replacingAnchors(in: text) { id in
                layouts[id].map { ($0.tex, $0.display, $0.columns) }
            }
        }
    }

    /// Pad at the raster's natural scale, so a one-cell reservation doesn't
    /// enlarge short inline glyphs. Ghostty centers and clips the mask per row.
    private func install(_ image: CGImage, layout: Layout, id: UInt32, on pointer: ghostty_surface_t) -> Bool {
        let width = Int(ceil(Double(image.width * layout.columns) / layout.width))
        let height = Int(ceil(Double(image.height * layout.rows) / layout.height))
        guard width <= 8192, height <= 4096, width * height <= 8 * 1024 * 1024,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let alpha = context.data else { return false }
        let ink = CGRect(x: (width - image.width) / 2, y: (height - image.height) / 2,
                         width: image.width, height: image.height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: ink)
        return ghostty_surface_set_formula_mask(pointer, id, UInt32(layout.columns), UInt32(layout.rows),
                                               alpha.assumingMemoryBound(to: UInt8.self), UInt32(width), UInt32(height))
    }

    func prepare(_ request: ControlRequest) async -> ControlCallResult {
        guard request.params["protocol_version"] == .int(3) else {
            return .err(code: "unsupported_version", message: "Formula renderer protocol 3 required", data: nil)
        }
        guard case .string(let rawID)? = request.params["surface_id"], let id = UUID(uuidString: rawID),
              case .string(let tex)? = request.params["tex"], !tex.isEmpty, tex.utf8.count <= 8192,
              !tex.unicodeScalars.contains(where: { ($0.value < 32 && ![9, 10, 13].contains($0.value)) || (127...159).contains($0.value) }),
              case .bool(let display)? = request.params["display"],
              case .int(let columns)? = request.params["max_columns"], (1...4096).contains(columns) else {
            return .err(code: "invalid_params", message: "Expected a surface UUID, TeX, display flag and positive column limit", data: nil)
        }
        guard let surface = GhosttyApp.terminalSurfaceRegistry.surface(id: id) as? TerminalSurface,
              surface.hasLiveSurface, let pointer = surface.surface else {
            return .err(code: "not_found", message: "Terminal surface not available", data: nil)
        }
        let generation = surface.runtimeSurfaceGeneration
        let size = ghostty_surface_size(pointer)
        guard size.cell_width_px > 0, size.cell_height_px > 0, size.columns > 0 else {
            return .err(code: "unavailable", message: "Terminal grid not ready", data: nil)
        }
        let image: CGImage
        do {
            image = try await raster(tex: tex, display: display, key: (display ? "D" : "I") + tex)
        } catch {
            return .err(code: "invalid_formula", message: "Formula could not be typeset", data: nil)
        }
        guard surface.runtimeSurfaceGeneration == generation, surface.hasLiveSurface else {
            return .err(code: "not_found", message: "Terminal surface was replaced", data: nil)
        }
        // A text em occupies roughly 80% of terminal line height.
        let lineFraction = 0.8 / Double(TerminalMathTypesetter.pixelsPerEm)
        let height = Double(image.height) * lineFraction
        let width = Double(image.width) * lineFraction * Double(size.cell_height_px) / Double(size.cell_width_px)
        let maxColumns = Double(min(columns, Int64(size.columns), 256))
        let scale = min(1, maxColumns / width, (display ? 256.0 : 1.0) / height)
        let layout = Layout(tex: tex, display: display, width: min(maxColumns, width * scale), height: min(display ? 256 : 1, height * scale))
        let entries = currentEntries(surface) ?? Entries(generation: generation)
        let formulaID: UInt32
        if let existing = entries.byLayout[layout] {
            formulaID = existing
        } else {
            // Never recycle a live ID: retained terminal text must not acquire a different meaning.
            guard entries.byID.count < 32_768, entries.sourceBytes + tex.utf8.count <= 8 * 1024 * 1024 else {
                return .err(code: "limit_exceeded", message: "Surface formula index is full", data: nil)
            }
            formulaID = 0x5a000001 + UInt32(entries.byID.count)
            guard install(image, layout: layout, id: formulaID, on: pointer) else {
                return .err(code: "limit_exceeded", message: "Formula mask could not be retained", data: nil)
            }
            entries.byID[formulaID] = layout
            entries.byLayout[layout] = formulaID
            entries.sourceBytes += tex.utf8.count
            surfaces.setObject(entries, forKey: surface)
        }
        return .ok(.object(["id": .int(Int64(formulaID)), "columns": .int(Int64(layout.columns)), "rows": .int(Int64(layout.rows))]))
    }
}
