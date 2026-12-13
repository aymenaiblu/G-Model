import Foundation
import SwiftUI
import AppKit
import simd
import UniformTypeIdentifiers

enum LengthUnit: String, CaseIterable, Identifiable, Codable {
    case mm, cm, m
    var id: String { rawValue }
    var perMetre: Double { self == .mm ? 1000 : (self == .cm ? 100 : 1) }
    var defaultDecimals: Int { self == .mm ? 0 : (self == .cm ? 1 : 3) }
    var dxfCode: Int { self == .mm ? 4 : (self == .cm ? 5 : 6) }
}

enum DrawTool: String, CaseIterable, Identifiable {
    case select = "Select / pan", sectionLine = "Section line", dimension = "Dimension", horizontal = "Horizontal",
         vertical = "Vertical", level = "Level", text = "Note", calibrate = "Set scale"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .select: return "hand.point.up.left"
        case .sectionLine: return "line.diagonal"
        case .dimension: return "ruler"
        case .horizontal: return "arrow.left.and.right"
        case .vertical: return "arrow.up.and.down"
        case .level: return "arrowtriangle.down"
        case .text: return "text.bubble"
        case .calibrate: return "scalemass"
        }
    }
    var hint: String {
        switch self {
        case .select: return "Drag to pan · scroll or pinch to zoom · drag a note or dimension to move it · Delete removes the selected one"
        case .sectionLine: return "On the plan, click A then A′. The section looks to the left of A→A′ (use Flip to look the other way)."
        case .dimension: return "Click two points (they snap to the cut). Drag the dimension afterwards to move it away."
        case .horizontal: return "Click two points: the horizontal distance between them."
        case .vertical: return "Click two points: the vertical distance between them."
        case .level: return "Click a point to mark its level (height)."
        case .text: return "Click where the note goes, then type it in the panel."
        case .calibrate: return "Click the two ends of a distance you know, then type its real length in the panel."
        }
    }
}

/// State for the Plans & Sections tab: a levelled point cloud, its cuts (plans and sections A–A′), their
/// annotations, the view style and exports.
@MainActor
final class DrawingState: ObservableObject {
    // Source
    @Published var sourceURL: URL?
    @Published var sourceName = ""
    @Published var loading = false
    @Published var error: String?
    @Published var status = ""
    @Published var pointCount = 0
    @Published var sourceCount = 0
    @Published var levelInfo = ""
    @Published var fromModelTab = false
    /// Added to plan coordinates in DXF exports (non-zero only for very large source coordinates).
    var planOffset = SIMD2<Double>(0, 0)
    private(set) var P: [SIMD3<Float>] = []          // levelled, Z up
    private(set) var C: [SIMD3<UInt8>] = []
    private var raw: [SIMD3<Float>] = []
    private var rotation = matrix_identity_double3x3  // P = rotation · raw + shift
    private var shift = SIMD3<Double>.zero
    @Published var yawDegrees = 0.0
    private(set) var bmin = SIMD3<Float>.zero
    private(set) var bmax = SIMD3<Float>(repeating: 1)
    var extent: Double { Double(simd_reduce_max(bmax - bmin)) }

    // Scale
    @Published var metresPerUnit: Double?
    @Published var calibrationLength = ""

    // Cuts
    @Published var cuts: [CutDefinition] = []
    @Published var current: UUID?
    @Published var layer = SectionLayer()
    /// The cut the current layer was rendered for (the canvas waits for it before drawing a newly chosen cut).
    @Published var layerCut: CutDefinition?
    @Published var detail: SectionLayer?
    @Published var working = false
    @Published var overview: (image: CGImage?, u0: Double, v0: Double, pixel: Double)?

    // Style and units
    @Published var style = SectionStyle() { didSet { if oldValue != style { scheduleRender() } } }
    @Published var unit: LengthUnit = LengthUnit(rawValue: UserDefaults.standard.string(forKey: "lengthUnit") ?? "mm") ?? .mm {
        didSet { UserDefaults.standard.set(unit.rawValue, forKey: "lengthUnit"); decimals = unit.defaultDecimals; canvas.redraw() }
    }
    @Published var decimals = (LengthUnit(rawValue: UserDefaults.standard.string(forKey: "lengthUnit") ?? "mm") ?? .mm).defaultDecimals { didSet { canvas.redraw() } }
    @Published var showUnit = true { didSet { canvas.redraw() } }
    @Published var showGrid = true { didSet { canvas.redraw() } }
    @Published var showOutline = true { didSet { canvas.redraw() } }
    @Published var showCutPoints = true { didSet { canvas.redraw() } }
    @Published var showBeyond = true { didSet { canvas.redraw() } }
    @Published var textSize = 11.0 { didSet { canvas.redraw() } }
    @Published var showKeyPlan = true { didSet { canvas.redraw() } }

    // Tools
    @Published var tool: DrawTool = .select { didSet { pending = []; canvas.redraw() } }
    @Published var pending: [SIMD2<Double>] = []
    @Published var selected: UUID? { didSet { canvas.redraw() } }
    @Published var snap = true
    @Published var cursor: SIMD2<Double>?

    let canvas = DrawingCanvasController()
    private var renderTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    static var maxPoints: Int { PointBudget.drawings }

    init() { canvas.state = self }

    var cut: CutDefinition? { cuts.first { $0.id == current } }
    var cutIndex: Int? { cuts.firstIndex { $0.id == current } }
    var isMetric: Bool { metresPerUnit != nil }

    // MARK: Formatting

    func length(_ units: Double) -> String {
        guard let m = metresPerUnit else { return String(format: "%.3f u", units) }
        let v = units * m * unit.perMetre
        return String(format: "%.\(decimals)f", v) + (showUnit ? " \(unit.rawValue)" : "")
    }

    func level(_ z: Double) -> String {
        guard let m = metresPerUnit else { return String(format: "%+.3f u", z) }
        let v = z * m * unit.perMetre
        return (v >= 0 ? "+" : "−") + String(format: "%.\(decimals)f", abs(v)) + (showUnit ? " \(unit.rawValue)" : "")
    }

    func area(_ units2: Double) -> String {
        guard let m = metresPerUnit else { return String(format: "%.3f u²", units2) }
        return String(format: "%.3f m²", units2 * m * m)
    }

    // MARK: Loading

    func choose() {
        let p = NSOpenPanel()
        p.allowsOtherFileTypes = true
        p.message = "Open a point cloud (PLY, E57, PTS, XYZ) or a mesh (OBJ, USDZ, PLY)"
        if p.runModal() == .OK, let u = p.url { load(u) }
    }

    func load(_ url: URL) {
        loading = true
        error = nil
        sourceURL = url
        sourceName = url.deletingPathExtension().lastPathComponent
        fromModelTab = false
        planOffset = .zero
        Task.detached(priority: .userInitiated) {
            do {
                let m = try ModelData.load(url)
                var pts: [SIMD3<Float>]
                var cols: [SIMD3<UInt8>]
                var total = m.sourceCount
                if m.kind == .mesh {
                    // Sample the surface evenly, coloured from the texture.
                    let em = ExportModel(positions: m.positions.map { SIMD3<Double>($0) }, colors: m.colors, uvs: m.uvs,
                                         faces: m.faces, faceMaterial: m.faceMaterial, materials: m.materials)
                    let c = MeshCloud.sample(em, count: PointBudget.drawings)
                    pts = c.positions.map { SIMD3<Float>($0) }
                    cols = c.colors
                    total = pts.count
                } else {
                    pts = m.positions
                    cols = m.colors
                }
                let (initial, _) = WorkspaceState.initialPlacement(url)
                let R = initial.R
                pts = pts.map { SIMD3<Float>(R * SIMD3<Double>($0)) }
                let finalPts = pts, finalCols = cols, finalTotal = total
                await MainActor.run {
                    self.install(points: finalPts, colors: finalCols, total: finalTotal, metres: nil, autoLevel: true)
                }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; self.loading = false }
            }
        }
    }

    /// From the Model tab: already levelled, rotated and (optionally) scaled there.
    func load(points: [SIMD3<Double>], colors: [SIMD3<UInt8>], name: String, source: URL?, metres: Bool) {
        sourceURL = source
        sourceName = name
        fromModelTab = true
        // Keep the Model tab's coordinates, so saved cuts and DXF plans line up with the model; only very large
        // (e.g. UTM) coordinates are shifted for single precision, and the shift is added back in DXF plans.
        var c = SIMD3<Double>.zero
        if let f = points.first {
            var lo = f, hi = f
            for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            if max(abs(lo.x), abs(lo.y), abs(hi.x), abs(hi.y)) > 10_000 {
                c = SIMD3(((lo.x + hi.x) / 2).rounded(), ((lo.y + hi.y) / 2).rounded(), 0)
            }
        }
        planOffset = SIMD2(c.x, c.y)
        let pts = points.map { SIMD3<Float>($0 - c) }
        install(points: pts, colors: colors, total: points.count, metres: metres ? 1 : nil, autoLevel: false)
        levelInfo = "Levelled and oriented in the Model tab."
    }

    private func install(points: [SIMD3<Float>], colors: [SIMD3<UInt8>], total: Int, metres: Double?, autoLevel: Bool) {
        // Thin very large clouds evenly.
        var pts = points, cols = colors
        // Drop points with invalid coordinates (some E57 and mesh files contain them).
        if pts.contains(where: { !($0.x.isFinite && $0.y.isFinite && $0.z.isFinite) }) {
            let keep = pts.indices.filter { pts[$0].x.isFinite && pts[$0].y.isFinite && pts[$0].z.isFinite }
            pts = keep.map { points[$0] }
            cols = cols.count == points.count ? keep.map { colors[$0] } : []
        }
        if pts.count > Self.maxPoints {
            let step = Double(pts.count) / Double(Self.maxPoints)
            let idx = (0..<Self.maxPoints).map { Int(Double($0) * step) }
            let p0 = pts, c0 = cols
            pts = idx.map { p0[$0] }
            cols = c0.isEmpty ? [] : idx.map { c0[$0] }
        }
        raw = pts
        C = cols
        pointCount = pts.count
        sourceCount = total
        metresPerUnit = metres
        rotation = matrix_identity_double3x3
        shift = .zero
        yawDegrees = 0
        cuts = []
        loading = false
        if autoLevel { self.autoLevel() } else { applyTransform(autoYaw: false) }
    }

    // MARK: Orientation (files opened here)

    func autoLevel() {
        guard !raw.isEmpty else { return }
        working = true
        let pts = raw
        Task.detached(priority: .userInitiated) {
            var sample = pts
            if sample.count > 400_000 { let s = sample.count / 400_000; sample = stride(from: 0, to: pts.count, by: s).map { pts[$0] } }
            let wp = sample.map { SIMD3<Double>($0) }
            let plane = WorkspaceState.levelPlane(wp, near: SIMD3(0, 0, 1)) ?? WorkspaceState.levelPlane(wp, near: nil)
            await MainActor.run {
                if let pl = plane {
                    self.rotation = Geometry.rotationToZ(pl.normal)
                    self.shift = SIMD3(0, 0, pl.d)
                    self.levelInfo = String(format: "Levelled on the floor or ground plane (%.0f%% of points), squared to the main walls.", pl.share * 100)
                } else {
                    self.levelInfo = "No floor plane found; use the rotation buttons."
                }
                self.applyTransform(autoYaw: true)
            }
        }
    }

    func rotate90(axis: Int) {
        let R = axis == 0 ? Geometry.rotationX90(1) : (axis == 1 ? Geometry.rotationY90(1) : Geometry.rotationZ(.pi / 2))
        rotation = R * rotation
        shift = R * shift
        levelInfo = "Rotated by hand."
        applyTransform(autoYaw: false)
    }

    func setYaw(_ deg: Double) {
        let d = deg - yawDegrees
        yawDegrees = deg
        let R = Geometry.rotationZ(d * .pi / 180)
        rotation = R * rotation
        shift = R * shift
        applyTransform(autoYaw: false)
    }

    private func applyTransform(autoYaw: Bool) {
        let pts = raw
        let R00 = rotation, t00 = shift
        working = true
        Task.detached(priority: .userInitiated) {
            var R0 = R00, t0 = t00
            func transform(_ R: simd_double3x3, _ t: SIMD3<Double>) -> [SIMD3<Float>] {
                let Rf = simd_float3x3(SIMD3<Float>(R[0]), SIMD3<Float>(R[1]), SIMD3<Float>(R[2]))
                let tf = SIMD3<Float>(t)
                return pts.map { Rf * $0 + tf }
            }
            var yaw = 0.0
            if autoYaw {
                let lev = transform(R0, t0)
                var lo = Float.greatestFiniteMagnitude, hi = -lo
                for p in lev { lo = min(lo, p.z); hi = max(hi, p.z) }
                let above = lev.filter { $0.z > lo + 0.05 * (hi - lo) }
                yaw = Geometry.principalYaw(above.isEmpty ? lev : above)
                let Rz = Geometry.rotationZ(yaw)
                R0 = Rz * R0; t0 = Rz * t0
            }
            let out = transform(R0, t0)
            var lo = out.first ?? .zero, hi = lo
            for p in out { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            let R1 = R0, t1 = t0, lo1 = lo, hi1 = hi
            await MainActor.run {
                self.rotation = R1
                self.shift = t1
                if autoYaw { self.yawDegrees = 0 }
                self.P = out
                self.bmin = lo1
                self.bmax = hi1
                self.working = false
                self.overview = Sections.overview(points: out, colors: self.C, darkPaper: self.style.darkPaper)
                if self.cuts.isEmpty && !self.loadSaved() { self.addPlan(at: Double(lo1.z) + 0.33 * Double(hi1.z - lo1.z)) }
                self.scheduleRender(fit: true)
            }
        }
    }

    // MARK: Cuts

    func addPlan(at h: Double? = nil) {
        let z = h ?? (cut?.kind == .plan ? (cut?.height ?? 0) + 0.25 * extent : Double(bmin.z) + 0.33 * Double(bmax.z - bmin.z))
        let c = CutDefinition(name: "Plan \(level(z))", kind: .plan, height: z, depth: max(extent * 0.25, 1e-3),
                              thickness: max(extent * 0.006, 1e-4))
        cuts.append(c)
        current = c.id
        scheduleRender(fit: true)
    }

    private func nextSectionLetter() -> String {
        let used = Set(cuts.filter { $0.kind == .section }.map { String($0.name.prefix(1)) })
        for ch in "ABCDEFGHJKLMNPQRSTUVWXYZ" where !used.contains(String(ch)) { return String(ch) }
        return "S"
    }

    func addSection(from a: SIMD2<Double>, to b: SIMD2<Double>) {
        guard simd_length(b - a) > 1e-9 else { return }
        let L = nextSectionLetter()
        let c = CutDefinition(name: "\(L)–\(L)′", kind: .section, a: [a.x, a.y], b: [b.x, b.y],
                              depth: max(Double(max(bmax.x - bmin.x, bmax.y - bmin.y)) * 0.5, 1e-3),
                              thickness: max(extent * 0.006, 1e-4))
        cuts.append(c)
        current = c.id
        tool = .select
        scheduleRender(fit: true)
    }

    func select(_ id: UUID) {
        current = id
        selected = nil
        pending = []
        if cut?.kind == .section && tool == .sectionLine { tool = .select }
        scheduleRender(fit: true)
    }

    func deleteCut(_ id: UUID) {
        cuts.removeAll { $0.id == id }
        if current == id { current = cuts.first?.id }
        if cuts.isEmpty { addPlan() } else { scheduleRender(fit: true) }
        save()
    }

    func updateCut(_ f: (inout CutDefinition) -> Void) {
        guard let i = cutIndex else { return }
        var c = cuts[i]
        f(&c)
        if c.kind == .plan { c.name = "Plan \(level(c.height))" }
        guard c != cuts[i] else { return }          // sliders can write back an unchanged value: no re-render
        cuts[i] = c
        scheduleRender()
    }

    // MARK: Rendering

    func scheduleRender(fit: Bool = false) {
        renderTask?.cancel()
        detail = nil
        guard let c = cut, !P.isEmpty else { canvas.redraw(); return }
        let pts = P, cols = C, st = style
        working = true
        renderTask = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: 90_000_000)
            if Task.isCancelled { return }
            let l = Sections.render(points: pts, colors: cols, cut: c, style: st, maxPixels: 3000)
            if Task.isCancelled { return }
            guard let owner = self else { return }
            await MainActor.run {
                guard owner.current == c.id else { return }
                owner.layer = l
                owner.layerCut = c
                owner.working = false
                owner.status = "\(l.cutCount.formatted()) points in the cut · \(l.beyondCount.formatted()) \(c.kind == .plan ? "below" : "beyond") · \(l.outlines.count) outlines"
                if fit { owner.canvas.fit() } else { owner.canvas.redraw(); owner.canvas.refreshDetail() }
                owner.save()
            }
        }
    }

    /// Sharper render of the visible part when zoomed in beyond the base image's resolution.
    func requestDetail(window: (u0: Double, v0: Double, u1: Double, v1: Double), pixels: Int) {
        detailTask?.cancel()
        guard let c = cut, !P.isEmpty else { return }
        let pts = P, cols = C, st = style
        detailTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            let l = Sections.render(points: pts, colors: cols, cut: c, style: st, maxPixels: pixels, window: window, outlines: false)
            if Task.isCancelled { return }
            guard let owner = self else { return }
            await MainActor.run {
                guard owner.current == c.id else { return }
                owner.detail = l
                owner.canvas.redraw()
            }
        }
    }

    // MARK: Clicks from the canvas (drawing coordinates)

    /// Nearest cut point or outline vertex within `radius` (drawing units).
    func snapped(_ p: SIMD2<Double>, radius: Double) -> SIMD2<Double>? {
        guard snap else { return nil }
        var best: SIMD2<Double>?
        var bd = radius * radius
        for pl in layer.outlines {
            for q in pl.points {
                let d = simd_length_squared(q - p)
                if d < bd { bd = d; best = q }
            }
        }
        if best != nil { return best }
        for q in layer.cutPoints {
            let qd = SIMD2<Double>(Double(q.x), Double(q.y))
            let d = simd_length_squared(qd - p)
            if d < bd { bd = d; best = qd }
        }
        return best
    }

    func click(_ p: SIMD2<Double>) {
        guard let i = cutIndex else { return }
        switch tool {
        case .select:
            return
        case .sectionLine:
            guard cuts[i].kind == .plan else { status = "Draw section lines on a plan."; return }
            pending.append(p)
            if pending.count == 2 { let a = pending[0], b = pending[1]; pending = []; addSection(from: a, to: b) }
        case .dimension, .horizontal, .vertical, .calibrate:
            pending.append(p)
            if pending.count == 2 {
                let a = pending[0], b = pending[1]
                pending = []
                if tool == .calibrate {
                    calibration = (a, b)
                    status = "Model distance \(String(format: "%.4f", simd_length(b - a))) units: type its real length in the panel and click Set Scale."
                } else {
                    let kind: DrawingAnnotation.Kind = tool == .dimension ? .dimension : (tool == .horizontal ? .horizontal : .vertical)
                    var a1 = DrawingAnnotation(kind: kind, points: [[a.x, a.y], [b.x, b.y]])
                    a1.offset = 14 / max(canvas.scale, 1e-9)
                    cuts[i].annotations.append(a1)
                    selected = a1.id
                }
            }
        case .level:
            var a1 = DrawingAnnotation(kind: .level, points: [[p.x, p.y]])
            if cuts[i].kind == .plan {
                // Height of the surface under the click (cut or below).
                let z = layer.sample(u: p.x, v: p.y).map { Double($0.z) } ?? cuts[i].height
                a1.offset = z
            }
            cuts[i].annotations.append(a1)
            selected = a1.id
        case .text:
            let a1 = DrawingAnnotation(kind: .text, points: [[p.x, p.y]], text: "Note")
            cuts[i].annotations.append(a1)
            selected = a1.id
        }
        canvas.redraw()
        save()
    }

    @Published var calibration: (SIMD2<Double>, SIMD2<Double>)?

    func applyCalibration() {
        guard let cal = calibration else { return }
        let a = cal.0, b = cal.1
        let d = simd_length(b - a)
        guard d > 0, let v = Double(calibrationLength.replacingOccurrences(of: ",", with: ".")), v > 0 else { return }
        metresPerUnit = (v / unit.perMetre) / d
        calibration = nil
        tool = .select
        status = "Scale set: \(length(d)) between the two points."
        canvas.redraw()
        save()
    }

    func annotation(_ id: UUID?) -> DrawingAnnotation? {
        guard let id, let c = cut else { return nil }
        return c.annotations.first { $0.id == id }
    }

    func updateAnnotation(_ id: UUID, _ f: (inout DrawingAnnotation) -> Void) {
        guard let i = cutIndex, let k = cuts[i].annotations.firstIndex(where: { $0.id == id }) else { return }
        f(&cuts[i].annotations[k])
        canvas.redraw()
    }

    func deleteSelected() {
        guard let id = selected, let i = cutIndex else { return }
        cuts[i].annotations.removeAll { $0.id == id }
        selected = nil
        canvas.redraw()
        save()
    }

    // MARK: Saving (next to the source)

    struct Saved: Codable {
        var app = "\(AppInfo.name) — \(AppInfo.credit)"
        var pointCount: Int
        var rotation: [Double]
        var shift: [Double]
        var metresPerUnit: Double?
        var cuts: [CutDefinition]
        var unit: LengthUnit
    }

    var savedURL: URL? {
        guard let s = sourceURL else { return nil }
        return s.appendingPathExtension(fromModelTab ? "modeltab.drawings.json" : "drawings.json")
    }

    func save() {
        guard let u = savedURL, !cuts.isEmpty else { return }
        let R = rotation.transpose
        let s = Saved(pointCount: pointCount, rotation: [R[0].x, R[0].y, R[0].z, R[1].x, R[1].y, R[1].z, R[2].x, R[2].y, R[2].z],
                      shift: [shift.x, shift.y, shift.z], metresPerUnit: metresPerUnit, cuts: cuts, unit: unit)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(s) { try? d.write(to: u) }
    }

    /// Restores saved cuts and annotations (the orientation is recomputed the same way).
    private func loadSaved() -> Bool {
        guard let u = savedURL, let d = try? Data(contentsOf: u), let s = try? JSONDecoder().decode(Saved.self, from: d),
              s.pointCount == pointCount, !s.cuts.isEmpty else { return false }
        cuts = s.cuts
        current = cuts.first?.id
        if metresPerUnit == nil { metresPerUnit = s.metresPerUnit }
        unit = s.unit
        status = "Saved cuts and notes restored."
        return true
    }

    // MARK: Export

    private func savePanel(_ name: String, _ types: [UTType], _ write: (URL) throws -> Void) {
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        p.allowedContentTypes = types
        if let s = sourceURL { p.directoryURL = s.deletingLastPathComponent() }
        if p.runModal() == .OK, let u = p.url {
            do { try write(u); status = "Saved \(u.lastPathComponent)." } catch { self.error = error.localizedDescription }
        }
    }

    var fileBase: String {
        let n = (cut?.name ?? "drawing").replacingOccurrences(of: "′", with: "'").replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "+", with: "")
        return "\(sourceName)_\(n)"
    }

    func exportPDF(denominator: Int?, paper: CGSize) {
        savePanel("\(fileBase).pdf", [.pdf]) { try DrawingExport.pdf(self, to: $0, denominator: denominator, paper: paper) }
    }

    func exportPNG() {
        savePanel("\(fileBase).png", [.png]) { try DrawingExport.png(self, to: $0) }
    }

    func exportDXF() {
        savePanel("\(fileBase).dxf", [UTType(filenameExtension: "dxf") ?? .data]) { try DrawingExport.dxf(self).write(to: $0, atomically: true, encoding: .utf8) }
    }

    func exportSVG() {
        savePanel("\(fileBase).svg", [.svg]) { try DrawingExport.svg(self).write(to: $0, atomically: true, encoding: .utf8) }
    }
}
