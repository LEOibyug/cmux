import CmuxControlSocket
import CmuxTerminal
import CoreGraphics
import Foundation
import GhosttyKit

extension Notification.Name {
    static let cmuxTerminalMathDidChange = Self("cmuxTerminalMathDidChange")
}

struct TerminalMathFormula {
    let tex: String
    let display: Bool
    let columns: Int
    let rows: Int
    let cellWidthFraction: Double
    let cellHeightFraction: Double
    let image: CGImage?
}

/// Only semantic layout lives for the lifetime of a terminal. Bitmaps are shared
/// across surfaces and can be discarded without invalidating scrollback anchors.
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
        var imageKey: String { (display ? "D" : "I") + tex }
    }

    private final class Entries {
        var byID: [UInt32: Layout] = [:]
        var byLayout: [Layout: UInt32] = [:]
        var sourceBytes = 0
        var reloading = Set<UInt32>()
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

    private func entries(for id: UUID) -> Entries? {
        guard let surface = GhosttyApp.terminalSurfaceRegistry.surface(id: id) as? TerminalSurface else { return nil }
        return surfaces.object(forKey: surface)
    }

    func hasFormulas(surfaceID: UUID) -> Bool { entries(for: surfaceID) != nil }

    typealias SourceDecoder = @Sendable (String) -> String

    /// Capture just the copy-on-write metadata, never a surface or bitmap, for off-main exports.
    func sourceDecoder(for surface: TerminalSurface) -> SourceDecoder? {
        guard let layouts = surfaces.object(forKey: surface)?.byID else { return nil }
        return { text in
            TerminalMathMarker.replacingAnchors(in: text) { id in
                layouts[id].map { ($0.tex, $0.display, $0.columns) }
            }
        }
    }

    func formula(surfaceID: UUID, id: UInt32) -> TerminalMathFormula? {
        guard let entries = entries(for: surfaceID), let layout = entries.byID[id] else { return nil }
        let key = layout.imageKey
        let image = images.object(forKey: key as NSString)
        if image == nil, entries.reloading.insert(id).inserted {
            Task { [weak entries] in
                let image = try? await raster(tex: layout.tex, display: layout.display, key: key)
                entries?.reloading.remove(id)
                if image != nil, entries != nil { notify(surfaceID) }
            }
        }
        return TerminalMathFormula(tex: layout.tex, display: layout.display, columns: layout.columns, rows: layout.rows,
                                   cellWidthFraction: layout.width, cellHeightFraction: layout.height, image: image)
    }

    func prepare(_ request: ControlRequest) async -> ControlCallResult {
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
        // A text em occupies roughly 80% of terminal line height.
        let lineFraction = 0.8 / Double(TerminalMathTypesetter.pixelsPerEm)
        let height = Double(image.height) * lineFraction
        let width = Double(image.width) * lineFraction * Double(size.cell_height_px) / Double(size.cell_width_px)
        let maxColumns = Double(min(columns, Int64(size.columns)))
        let scale = min(1, maxColumns / width, (display ? 256.0 : 1.0) / height)
        let layout = Layout(tex: tex, display: display, width: min(maxColumns, width * scale), height: min(display ? 256 : 1, height * scale))
        let entries = surfaces.object(forKey: surface) ?? Entries()
        let formulaID: UInt32
        if let existing = entries.byLayout[layout] {
            formulaID = existing
        } else {
            // Never recycle a live ID: retained terminal text must not acquire a different meaning.
            guard entries.byID.count < 32_768, entries.sourceBytes + tex.utf8.count <= 8 * 1024 * 1024 else {
                return .err(code: "limit_exceeded", message: "Surface formula index is full", data: nil)
            }
            formulaID = UInt32(entries.byID.count + 1)
            entries.byID[formulaID] = layout
            entries.byLayout[layout] = formulaID
            entries.sourceBytes += tex.utf8.count
            surfaces.setObject(entries, forKey: surface)
            notify(id)
        }
        return .ok(.object(["id": .int(Int64(formulaID)), "columns": .int(Int64(layout.columns)), "rows": .int(Int64(layout.rows))]))
    }

    private func notify(_ surfaceID: UUID) {
        NotificationCenter.default.post(name: .cmuxTerminalMathDidChange, object: surfaceID as NSUUID)
    }
}
