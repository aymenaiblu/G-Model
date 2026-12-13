import Foundation
import SwiftUI
import AppKit
import simd

enum WorkTool: Equatable {
    case navigate, point, distance, path, area, lasso
    case levelPoints, axisPoints, originPoint
    case controlPoint(UUID)

    var prompt: String {
        switch self {
        case .navigate: return "Drag to orbit · scroll or pinch to zoom · Option-drag (or two-finger drag) to pan"
        case .point: return "Click a point on the model to read its coordinates."
        case .distance: return "Click two points on the model."
        case .path: return "Click points along the path, then click Finish."
        case .area: return "Click the corners of the area, then click Finish."
        case .lasso: return "Drag around the parts to remove (or keep). Tip: use the Top or Front view first."
        case .levelPoints: return "Click three points on the floor or ground."
        case .axisPoints: return "Click two points along a wall that should run along X."
        case .originPoint: return "Click the point that should become the origin (0, 0, 0)."
        case .controlPoint: return "Click the control point on the model."
        }
    }
}

enum CoordinateChoice: String, CaseIterable, Identifiable {
    case model = "Model (levelled, origin 0,0,0)"
    case utm = "UTM (easting, northing, height)"
    case enu = "Local east-north-up from the origin"
    case source = "Original file coordinates (before G-Model edits)"
    var id: String { rawValue }
    var needsGeoreference: Bool { self == .utm || self == .enu }
}

enum ExportFormat: String, CaseIterable, Identifiable, Codable {
    case glb = "GLB (web, GitHub, Cesium, Blender)"
    case obj = "OBJ + MTL + textures (Blender, most 3D tools)"
    case ply = "PLY (Blender, CloudCompare, MeshLab)"
    case stl = "STL (ArchiCAD mesh import, 3D printing)"
    case e57 = "E57 point cloud (ArchiCAD, Revit, ReCap)"
    case xyz = "XYZ point cloud (ArchiCAD, CloudCompare)"
    case dxf = "DXF (AutoCAD, ArchiCAD: 3D faces + measurements)"
    case usdz = "USDZ (Blender, Apple Quick Look)"
    var id: String { rawValue }
    var ext: String {
        switch self {
        case .glb: return "glb"
        case .obj: return "obj"
        case .ply: return "ply"
        case .stl: return "stl"
        case .e57: return "e57"
        case .xyz: return "xyz"
        case .dxf: return "dxf"
        case .usdz: return "usdz"
        }
    }
    var meshOnly: Bool { self == .obj || self == .stl || self == .usdz }
    /// Formats written in the chosen coordinate system (others are always model coordinates).
    var usesCoordinateChoice: Bool { self == .ply || self == .e57 || self == .xyz || self == .dxf }
}

struct ModelStats {
    var size: SIMD3<Double>
    var minZ: Double
    var maxZ: Double
    var vertices: Int
    var faces: Int
    var deleted: Int
    var surfaceArea: Double?
}

/// Everything the Model tab edits: placement (level, rotate, scale), deletions, measurements,
/// georeference and exports. The loaded data is never modified, so every step can be undone.
@MainActor
final class WorkspaceState: ObservableObject {
    let scene = ModelSceneController()

    @Published var model: ModelData?
    @Published var loading = false
    @Published var busy = false
    @Published var status = ""
    @Published var error: String?

    // Placement: world = s·R·local + t (world is Z up).
    @Published private(set) var placement = Similarity()
    private(set) var vertexAlive: [Bool] = []
    private(set) var faceAlive: [Bool] = []
    @Published private(set) var deletedCount = 0

    private struct Snapshot { var placement: Similarity; var vertexAlive: [Bool]; var faceAlive: [Bool]; var measurements: [Measurement]; var metres: Bool }
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    // View
    @Published var orthographic = false { didSet { if oldValue != orthographic { scene.setOrthographic(orthographic, center: viewCenter) } } }
    @Published var showAxes = true { didSet { refreshAxes() } }
    @Published var showGrid = true { didSet { refreshAxes() } }
    @Published var pointSize: Double = 2 { didSet { scene.pointSize = CGFloat(pointSize) } }
    @Published var shaded = false { didSet { scene.setShading(shaded: shaded) } }
    @Published var flipTextureV = UserDefaults.standard.object(forKey: "flipTextureV") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(flipTextureV, forKey: "flipTextureV")
            rebuildScene(resetView: false)
        }
    }
    @Published var lastPreset: ViewPreset = .iso

    // Tools and measurements (points stored in model-local coordinates, so they follow every rotation and scale)
    @Published var tool: WorkTool = .navigate {
        didSet {
            pending = []
            scene.lassoEnabled = tool == .lasso
            refreshOverlays()
        }
    }
    @Published var pending: [SIMD3<Double>] = []
    @Published var lassoKeep = false
    @Published var measurements: [Measurement] = [] { didSet { refreshOverlays() } }
    @Published var selectedMeasurement: UUID? { didSet { refreshOverlays() } }
    @Published var metres = false
    @Published var crop = false { didSet { refreshCrop() } }
    @Published var cropLo = SIMD3<Double>(-1, -1, -1) { didSet { refreshCrop() } }
    @Published var cropHi = SIMD3<Double>(1, 1, 1) { didSet { refreshCrop() } }
    @Published var cropRange: (lo: SIMD3<Double>, hi: SIMD3<Double>) = (SIMD3(-1, -1, -1), SIMD3(1, 1, 1))
    @Published var stats: ModelStats?

    // Georeference
    @Published var geo: Georeference? { didSet { refreshOverlays() } }
    @Published var mapTarget: UUID?          // nil = the origin pin; otherwise a control point

    // Export
    @Published var formats: Set<ExportFormat> = [.glb, .obj, .ply, .e57, .dxf]
    @Published var coordinates: CoordinateChoice = .model
    @Published var glbBudgetMB: Double = 20
    @Published var glbMaxTexture = 4096
    @Published var cloudFromMeshPoints = 2_000_000
    @Published var exportLog: [String] = []
    @Published var lastExportFolder: URL?
    @Published var lastReport: URL?

    private(set) var worldExtent = 1.0
    private(set) var viewCenter = SIMD3<Double>.zero

    init() {
        scene.onPick = { [weak self] p in self?.picked(p) }
        scene.onLasso = { [weak self] poly in self?.lasso(poly) }
        scene.pointSize = CGFloat(pointSize)
        applyBackdrop()
    }

    // MARK: Background and units

    enum Backdrop: String, CaseIterable, Identifiable {
        case dark = "Dark", grey = "Grey", white = "White", custom = "Custom"
        var id: String { rawValue }
    }
    @Published var backdrop: Backdrop = Backdrop(rawValue: UserDefaults.standard.string(forKey: "modelBackdrop") ?? "") ?? .dark {
        didSet { applyBackdrop() }
    }
    @Published var backdropColor: Color = WorkspaceState.storedBackdropColor() {
        didSet { if backdrop == .custom { applyBackdrop() } }
    }

    private static func storedBackdropColor() -> Color {
        let v = (UserDefaults.standard.string(forKey: "modelBackdropRGB") ?? "").split(separator: ",").compactMap { Double($0) }
        return v.count == 3 ? Color(red: v[0], green: v[1], blue: v[2]) : Color(red: 0.85, green: 0.82, blue: 0.76)
    }

    var backdropNSColor: NSColor {
        switch backdrop {
        case .dark: return NSColor(calibratedWhite: 0.11, alpha: 1)
        case .grey: return NSColor(calibratedWhite: 0.42, alpha: 1)
        case .white: return NSColor(calibratedWhite: 1, alpha: 1)
        case .custom: return NSColor(backdropColor)
        }
    }

    func applyBackdrop() {
        UserDefaults.standard.set(backdrop.rawValue, forKey: "modelBackdrop")
        if backdrop == .custom, let c = NSColor(backdropColor).usingColorSpace(.sRGB) {
            UserDefaults.standard.set("\(c.redComponent),\(c.greenComponent),\(c.blueComponent)", forKey: "modelBackdropRGB")
        }
        scene.setBackground(backdropNSColor)
        if model != nil { refreshAxes() }
    }

    /// Unit for lengths shown in the Model tab (when the model is in metres).
    @Published var displayUnit: LengthUnit = LengthUnit(rawValue: UserDefaults.standard.string(forKey: "modelUnit") ?? "m") ?? .m {
        didSet { UserDefaults.standard.set(displayUnit.rawValue, forKey: "modelUnit"); refreshOverlays() }
    }

    /// A length in the chosen unit (model units when not scaled).
    func len(_ v: Double) -> String {
        guard metres else { return String(format: "%.3f units", v) }
        let d = displayUnit.defaultDecimals
        return String(format: "%.\(d)f %@", v * displayUnit.perMetre, displayUnit.rawValue)
    }

    /// An area: m² for large areas, otherwise in the chosen unit squared.
    func areaText(_ a: Double) -> String {
        guard metres else { return String(format: "%.3f units²", a) }
        if displayUnit == .m || a >= 1 { return String(format: "%.3f m²", a) }
        let k = displayUnit.perMetre
        return String(format: displayUnit == .mm ? "%.0f %@²" : "%.1f %@²", a * k * k, displayUnit.rawValue)
    }

    /// Sends the edited model (in world coordinates, deletions removed, meshes sampled) to Plans & Sections.
    func sendToDrawings(_ d: DrawingState, then: @escaping () -> Void) {
        guard let em = exportModel(meshOnly: false) else { return }
        let isMetres = metres, nm = name, src = model?.source
        busy = true
        status = "Preparing the model for Plans & Sections…"
        Task.detached(priority: .userInitiated) {
            let c = em.isMesh ? MeshCloud.sample(em, count: PointBudget.drawings) : em
            let pts = c.positions, cols = c.colors
            await MainActor.run {
                d.load(points: pts, colors: cols, name: nm, source: src, metres: isMetres)
                self.busy = false
                self.done("Sent to Plans & Sections (\(pts.count.formatted()) points\(em.isMesh ? " sampled from the mesh" : "")).")
                then()
            }
        }
    }

    /// Processing history of this model (saved with the edits and written into the export report).
    @Published var history: [String] = []
    private static let stampFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// Shows a message and records the operation in the history.
    func done(_ msg: String) {
        status = msg
        history.append("\(Self.stampFormat.string(from: Date()))  \(msg)")
    }

    var unit: String { metres ? "m" : "units" }
    var name: String { model?.source.deletingPathExtension().lastPathComponent ?? "model" }

    // MARK: Coordinates

    func world(_ l: SIMD3<Double>) -> SIMD3<Double> { placement.apply(l) }
    func local(_ w: SIMD3<Double>) -> SIMD3<Double> { placement.R.transpose * (w - placement.T) / placement.s }
    private func arr(_ v: SIMD3<Double>) -> [Double] { [v.x, v.y, v.z] }

    /// World coordinates of (a sample of) the remaining points.
    func worldSample(max n: Int = 200_000) -> [SIMD3<Double>] {
        guard let m = model else { return [] }
        let alive = vertexAlive
        let step = max(1, m.vertexCount / n)
        var out: [SIMD3<Double>] = []
        out.reserveCapacity(m.vertexCount / step + 1)
        var i = 0
        while i < m.vertexCount {
            if alive[i] { out.append(world(SIMD3<Double>(m.positions[i]))) }
            i += step
        }
        return out
    }

    func worldBounds() -> (SIMD3<Double>, SIMD3<Double>) {
        let pts = worldSample()
        guard var lo = pts.first else { return (.zero, .zero) }
        var hi = lo
        for p in pts { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (lo, hi)
    }

    // MARK: Loading

    func choose() {
        let p = NSOpenPanel()
        p.allowsOtherFileTypes = true
        p.message = "Open a mesh (OBJ, PLY, USDZ, USD, STL, DAE) or a point cloud (PLY, E57, PTS, XYZ)"
        if p.runModal() == .OK, let u = p.url { open(u) }
    }

    func open(_ url: URL) {
        loading = true
        error = nil
        status = "Loading \(url.lastPathComponent)…"
        Task.detached(priority: .userInitiated) {
            do {
                let m = try ModelData.load(url)
                await MainActor.run { self.install(m) }
            } catch {
                await MainActor.run {
                    self.loading = false
                    self.error = error.localizedDescription
                    self.status = ""
                }
            }
        }
    }

    private func install(_ m: ModelData) {
        model = m
        placement = Similarity()
        vertexAlive = [Bool](repeating: true, count: m.vertexCount)
        faceAlive = [Bool](repeating: true, count: m.faceCount)
        deletedCount = 0
        undoStack = []
        redoStack = []
        updateUndoFlags()
        measurements = []
        pending = []
        tool = .navigate
        geo = nil
        metres = false
        crop = false
        history = []
        let (initial, axisNote) = Self.initialPlacement(m.source)
        initialPlacement = initial
        placement = initial
        done("Opened \(m.source.lastPathComponent) (\(axisNote)).")
        let loadedSidecar = loadSidecar()
        rebuildScene(resetView: true)
        loading = false
        var s = m.kind == .mesh
            ? "\(m.faceCount.formatted()) faces, \(m.vertexCount.formatted()) vertices\(m.hasTexture ? ", textured" : "")"
            : "\(m.vertexCount.formatted()) points"
        if loadedSidecar { s += " · saved edits restored" }
        status = ([s, axisNote] + m.notes).joined(separator: " · ")
        computeStats()
    }

    private var initialPlacement = Similarity()

    /// Up axis by file convention: OBJ, USD and other scene formats are Y-up (Object Capture, Blender); COLMAP /
    /// OpenMVS results are in COLMAP's frame, where the orientation aligner puts gravity along +Y (up = −Y);
    /// PLY, E57 and text clouds are taken as Z-up. Any of these can be corrected with Orient › Rotate X ±90°.
    nonisolated static func initialPlacement(_ url: URL) -> (Similarity, String) {
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()
        var p = Similarity()
        if path.contains("/colmap_openmvs/") {
            p.R = WorkspaceState.rotation(axis: 0, degrees: -90)
            return (p, "COLMAP frame: −Y taken as up")
        }
        if ["obj", "usdz", "usd", "usdc", "usda", "dae", "scn", "abc", "glb", "gltf"].contains(ext) || path.contains("/object_capture/") {
            p.R = WorkspaceState.rotation(axis: 0, degrees: 90)
            return (p, "Y-up file: turned to Z-up")
        }
        return (p, "Z-up file")
    }

    func rebuildScene(resetView: Bool) {
        scene.setModel(model, flipV: flipTextureV, shaded: shaded)
        scene.updateVisibility(vertexAlive: vertexAlive, faceAlive: faceAlive)
        placementChanged(resetView: resetView)
    }

    private func placementChanged(resetView: Bool = false) {
        scene.setPlacement(placement)
        let (lo, hi) = worldBounds()
        worldExtent = max(simd_length(hi - lo) / 2, 1e-6)
        viewCenter = (lo + hi) / 2
        cropRange = (lo - (hi - lo) * 0.05, hi + (hi - lo) * 0.05)
        if !crop { cropLo = lo; cropHi = hi }
        refreshAxes()
        refreshOverlays()
        refreshCrop()
        if resetView { setView(lastPreset) }
    }

    private func refreshAxes() {
        scene.setAxes(show: showAxes, grid: showGrid, extent: worldExtent * 1.2)
    }

    private func refreshCrop() {
        scene.setCropBox(crop ? (cropLo, cropHi) : nil)
    }

    func setView(_ p: ViewPreset) {
        lastPreset = p
        let (lo, hi) = worldBounds()
        scene.setView(p, center: (lo + hi) / 2, radius: simd_length(hi - lo) / 2, orthographic: orthographic)
    }

    // MARK: Undo

    private func snapshot() -> Snapshot { Snapshot(placement: placement, vertexAlive: vertexAlive, faceAlive: faceAlive, measurements: measurements, metres: metres) }

    private func pushUndo() {
        undoStack.append(snapshot())
        if undoStack.count > 20 { undoStack.removeFirst() }
        redoStack = []
        updateUndoFlags()
    }

    private func restore(_ s: Snapshot) {
        let visChanged = s.vertexAlive != vertexAlive || s.faceAlive != faceAlive
        placement = s.placement
        vertexAlive = s.vertexAlive
        faceAlive = s.faceAlive
        measurements = s.measurements
        metres = s.metres
        deletedCount = vertexAlive.filter { !$0 }.count
        if visChanged { scene.updateVisibility(vertexAlive: vertexAlive, faceAlive: faceAlive) }
        placementChanged()
        refitGeo()
        computeStats()
    }

    func undo() {
        guard let s = undoStack.popLast() else { return }
        redoStack.append(snapshot())
        restore(s)
        updateUndoFlags()
        done("Undone.")
    }

    func redo() {
        guard let s = redoStack.popLast() else { return }
        undoStack.append(snapshot())
        restore(s)
        updateUndoFlags()
        done("Redone.")
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // MARK: Orientation

    /// world' = k·Q·world + shift
    private func applyWorld(_ Q: simd_double3x3, scale k: Double = 1, shift: SIMD3<Double> = .zero, record: Bool = true) {
        if record { pushUndo() }
        var p = placement
        p.s *= k
        p.R = Q * placement.R
        p.T = k * (Q * placement.T) + shift
        placement = p
        placementChanged()
        refitGeo()
        computeStats()
    }

    nonisolated static func rotation(axis: Int, degrees: Double) -> simd_double3x3 {
        let a = degrees * .pi / 180, c = cos(a), s = sin(a)
        switch axis {
        case 0: return simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, c, -s), SIMD3(0, s, c)])
        case 1: return simd_double3x3(rows: [SIMD3(c, 0, s), SIMD3(0, 1, 0), SIMD3(-s, 0, c)])
        default: return simd_double3x3(rows: [SIMD3(c, -s, 0), SIMD3(s, c, 0), SIMD3(0, 0, 1)])
        }
    }

    /// Rotates the model about its centre (axes stay fixed, so the model turns relative to X, Y and Z).
    func rotate(axis: Int, degrees: Double) {
        let Q = Self.rotation(axis: axis, degrees: degrees)
        let c = viewCenter
        applyWorld(Q, shift: c - Q * c)
        done(String(format: "Rotated %.1f° about %@.", degrees, ["X", "Y", "Z"][axis]))
    }

    /// Finds the floor/ground: the largest plane whose normal is within 45° of the current up axis
    /// (any orientation if there is none), sets it to Z = 0 with up along +Z.
    func autoLevel() {
        let pts = worldSample()
        guard pts.count >= 100 else { return }
        busy = true
        status = "Levelling…"
        Task.detached(priority: .userInitiated) {
            let plane = WorkspaceState.levelPlane(pts, near: SIMD3(0, 0, 1)) ?? WorkspaceState.levelPlane(pts, near: nil)
            await MainActor.run {
                self.busy = false
                guard let pl = plane else { self.status = "No plane found; level with three points instead."; return }
                let Q = Geometry.rotationToZ(pl.normal)
                self.applyWorld(Q, shift: SIMD3(0, 0, pl.d))
                self.done(String(format: "Levelled on a plane holding %.0f%% of the points (now at Z = 0). If it picked a roof or a wall, use Level from 3 points.", pl.share * 100))
            }
        }
    }

    nonisolated static func levelPlane(_ pts: [SIMD3<Double>], near up: SIMD3<Double>?) -> (normal: SIMD3<Double>, d: Double, share: Double)? {
        var rng = SplitMix(seed: 11)
        var lo = pts[0], hi = pts[0]
        for p in pts { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let thr = 0.005 * simd_length(hi - lo)
        var best = (count: 0, n: SIMD3<Double>(0, 0, 1), d: 0.0)
        for _ in 0..<500 {
            let a = pts[Int(rng.next() % UInt64(pts.count))], b = pts[Int(rng.next() % UInt64(pts.count))]
            let c = pts[Int(rng.next() % UInt64(pts.count))]
            var n = simd_cross(b - a, c - a)
            let l = simd_length(n)
            if l < 1e-12 { continue }
            n /= l
            if let up, abs(simd_dot(n, up)) < cos(45 * Double.pi / 180) { continue }
            let d = -simd_dot(n, a)
            var cnt = 0
            for p in pts where abs(simd_dot(n, p) + d) < thr { cnt += 1 }
            if cnt > best.count { best = (cnt, n, d) }
        }
        guard best.count > 0 else { return nil }
        var inl: [SIMD3<Double>] = []
        for p in pts where abs(simd_dot(best.n, p) + best.d) < thr { inl.append(p) }
        var cen = SIMD3<Double>.zero
        for p in inl { cen += p }
        cen /= Double(inl.count)
        var C = simd_double3x3()
        for p in inl { let q = p - cen; C += simd_double3x3(rows: [q * q.x, q * q.y, q * q.z]) }
        var n = Geometry.smallestEigenvector(C)
        if let up {
            if simd_dot(n, up) < 0 { n = -n }
        } else {
            var side = 0.0
            for p in pts { side += simd_dot(n, p - cen) }
            if side < 0 { n = -n }
        }
        return (n, -simd_dot(n, cen), Double(best.count) / Double(pts.count))
    }

    func levelFromPoints(_ p: [SIMD3<Double>]) {
        guard p.count == 3 else { return }
        var n = simd_cross(p[1] - p[0], p[2] - p[0])
        guard simd_length(n) > 1e-12 else { status = "Those three points are in a line; try again."; return }
        n = simd_normalize(n)
        if n.z < 0 { n = -n }
        let Q = Geometry.rotationToZ(n)
        applyWorld(Q, shift: SIMD3(0, 0, -(Q * p[0]).z))
        done("Levelled: the three points are now at Z = 0.")
    }

    func alignAxis(_ p: [SIMD3<Double>]) {
        guard p.count == 2 else { return }
        let d = p[1] - p[0]
        guard d.x * d.x + d.y * d.y > 1e-18 else { return }
        let a = atan2(d.y, d.x) * 180 / .pi
        let Q = Self.rotation(axis: 2, degrees: -a)
        let c = viewCenter
        applyWorld(Q, shift: c - Q * c)
        done(String(format: "Turned %.1f° so that line runs along X.", -a))
    }

    /// Turns the main wall direction onto X (principal axis of the points in plan).
    func autoSquare() {
        let pts = worldSample()
        guard !pts.isEmpty else { return }
        let yaw = Geometry.principalYaw(pts.map { SIMD3<Float>($0) })
        let Q = Geometry.rotationZ(yaw)
        let c = viewCenter
        applyWorld(Q, shift: c - Q * c)
        done(String(format: "Squared to the main wall direction (%.1f°).", yaw * 180 / .pi))
    }

    func setOrigin(_ p: SIMD3<Double>) {
        applyWorld(matrix_identity_double3x3, shift: -p)
        done("Origin moved to the picked point.")
    }

    /// Puts the lowest part of the model (1st percentile of heights) at Z = 0 and centres it on the origin in plan.
    func dropToGround() {
        let pts = worldSample()
        guard !pts.isEmpty else { return }
        let z = pts.map { $0.z }.sorted()
        let z1 = z[min(z.count - 1, z.count / 100)]
        let (lo, hi) = worldBounds()
        let c = (lo + hi) / 2
        applyWorld(matrix_identity_double3x3, shift: SIMD3(-c.x, -c.y, -z1))
        done("Centred on the origin with its base at Z = 0.")
    }

    func resetPlacement() {
        pushUndo()
        placement = initialPlacement
        metres = false
        placementChanged()
        refitGeo()
        computeStats()
        done("Orientation and scale reset.")
    }

    // MARK: Cutting and deleting

    private func applyVertexMask(_ keep: (Int) -> Bool, verb: String) {
        guard let m = model else { return }
        pushUndo()
        var removed = 0
        for i in 0..<m.vertexCount where vertexAlive[i] && !keep(i) { vertexAlive[i] = false; removed += 1 }
        if m.kind == .mesh {
            for (fi, f) in m.faces.enumerated() where faceAlive[fi] {
                if !vertexAlive[Int(f.x)] || !vertexAlive[Int(f.y)] || !vertexAlive[Int(f.z)] { faceAlive[fi] = false }
            }
        }
        deletedCount = vertexAlive.filter { !$0 }.count
        scene.updateVisibility(vertexAlive: vertexAlive, faceAlive: faceAlive)
        placementChanged()
        computeStats()
        done("\(verb) \(removed.formatted()) \(m.kind == .mesh ? "vertices" : "points").")
    }

    func applyCrop(keepInside: Bool) {
        guard let m = model else { return }
        let lo = simd_min(cropLo, cropHi), hi = simd_max(cropLo, cropHi)
        let p = placement
        applyVertexMask({ i in
            let w = p.apply(SIMD3<Double>(m.positions[i]))
            let inside = w.x >= lo.x && w.x <= hi.x && w.y >= lo.y && w.y <= hi.y && w.z >= lo.z && w.z <= hi.z
            return keepInside ? inside : !inside
        }, verb: keepInside ? "Cropped away" : "Deleted")
        crop = false
    }

    private func lasso(_ poly: [CGPoint]) {
        guard let m = model else { return }
        let proj = scene.projector()
        let p = placement
        let keepInside = lassoKeep
        applyVertexMask({ i in
            guard let s = proj.project(p.apply(SIMD3<Double>(m.positions[i]))) else { return !keepInside ? true : false }
            let inside = ModelSceneController.inside(s.x, s.y, poly)
            return keepInside ? inside : !inside
        }, verb: keepInside ? "Kept the lasso; removed" : "Deleted")
    }

    func restoreDeleted() {
        guard model != nil else { return }
        pushUndo()
        vertexAlive = vertexAlive.map { _ in true }
        faceAlive = faceAlive.map { _ in true }
        deletedCount = 0
        scene.updateVisibility(vertexAlive: vertexAlive, faceAlive: faceAlive)
        placementChanged()
        computeStats()
        done("All deleted parts restored.")
    }

    // MARK: Picking and measuring

    private func picked(_ w: SIMD3<Double>?) {
        guard model != nil else { return }
        guard let w else {
            if tool != .navigate && tool != .lasso { status = "No surface under the cursor; click on the model." }
            return
        }
        let l = local(w)
        switch tool {
        case .navigate, .lasso:
            return
        case .point:
            addMeasurement(.point, [l])
        case .distance:
            pending.append(l)
            if pending.count == 2 { addMeasurement(.distance, pending); pending = [] }
        case .path, .area:
            pending.append(l)
        case .levelPoints:
            pending.append(l)
            if pending.count == 3 { let pts = pending.map(world); pending = []; tool = .navigate; levelFromPoints(pts) }
        case .axisPoints:
            pending.append(l)
            if pending.count == 2 { let pts = pending.map(world); pending = []; tool = .navigate; alignAxis(pts) }
        case .originPoint:
            tool = .navigate
            setOrigin(w)
        case .controlPoint(let id):
            if var g = geo, let i = g.controlPoints.firstIndex(where: { $0.id == id }) {
                g.controlPoints[i].model = arr(l)
                geo = g
                tool = .navigate
                status = "Model point set for \(g.controlPoints[i].name). Enter its latitude and longitude, or click it on the map."
                refitGeo()
            }
        }
        refreshOverlays()
    }

    func finishPending() {
        switch tool {
        case .path where pending.count >= 2: addMeasurement(.polyline, pending)
        case .area where pending.count >= 3: addMeasurement(.area, pending)
        default: break
        }
        pending = []
        refreshOverlays()
    }

    private func addMeasurement(_ k: Measurement.Kind, _ pts: [SIMD3<Double>]) {
        pushUndo()
        let n = measurements.filter { $0.kind == k }.count + 1
        let m = Measurement(kind: k, name: "\(k.rawValue) \(n)", points: pts.map(arr))
        measurements.append(m)
        selectedMeasurement = m.id
    }

    func deleteMeasurement(_ id: UUID) {
        pushUndo()
        measurements.removeAll { $0.id == id }
    }

    func rename(_ id: UUID, _ name: String) {
        if let i = measurements.firstIndex(where: { $0.id == id }) { measurements[i].name = name }
    }

    /// World-coordinate copy of a measurement (for display, CSV and DXF).
    func worldMeasurement(_ m: Measurement) -> Measurement {
        var w = m
        w.points = m.p.map { arr(world($0)) }
        return w
    }

    var northOffset: Double { geo?.headingDegrees ?? 0 }

    func lines(for m: Measurement) -> [(String, String)] {
        worldMeasurement(m).summary(unit: unit, north: northOffset, geo: geo, length: { self.len($0) }, areaText: { self.areaText($0) })
    }

    func shortLabel(_ m: Measurement) -> String {
        let w = worldMeasurement(m)
        let p = w.p
        switch m.kind {
        case .point:
            guard let a = p.first else { return "" }
            if let g = geo { let gp = g.geodetic(a); return String(format: "%.6f°, %.6f°", gp.lat, gp.lon) }
            return String(format: "%.2f, %.2f, %.2f", a.x, a.y, a.z)
        case .distance:
            guard p.count == 2 else { return "" }
            return len(simd_length(p[1] - p[0]))
        case .polyline:
            return len(Measurement.pathLength(p))
        case .area:
            return areaText(Measurement.polygon(p).area)
        }
    }

    /// Scales the whole model so a distance measurement has its real length.
    func setRealLength(_ id: UUID, metresValue: Double) {
        guard let m = measurements.first(where: { $0.id == id }), m.kind == .distance || m.kind == .polyline, metresValue > 0 else { return }
        let w = worldMeasurement(m).p
        let current = m.kind == .distance ? simd_length(w[1] - w[0]) : Measurement.pathLength(w)
        guard current > 1e-12 else { return }
        let k = metresValue / current
        applyWorld(matrix_identity_double3x3, scale: k)
        metres = true
        done(String(format: "Scaled by %.5f: %@ is now %.3f m. Measurements and exports are in metres.", k, m.name, metresValue))
    }

    func refreshOverlays() {
        let items = measurements.map { m -> ModelSceneController.Overlay in
            ModelSceneController.Overlay(points: m.p.map(world), closed: m.kind == .area, text: shortLabel(m),
                                         highlighted: m.id == selectedMeasurement)
        }
        var marks: [(SIMD3<Double>, String)] = []
        for c in geo?.controlPoints ?? [] { if let l = c.modelPoint { marks.append((world(l), c.name)) } }
        scene.setOverlays(items, pending: pending.map(world), marks: marks, extent: worldExtent)
    }

    // MARK: Statistics

    func computeStats() {
        guard let m = model else { stats = nil; return }
        let p = placement, va = vertexAlive, fa = faceAlive
        Task.detached(priority: .utility) {
            var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
            var n = 0
            for i in 0..<m.vertexCount where va[i] {
                let w = p.apply(SIMD3<Double>(m.positions[i]))
                lo = simd_min(lo, w); hi = simd_max(hi, w); n += 1
            }
            var area: Double?
            var nf = 0
            if m.kind == .mesh {
                var a = 0.0
                for (fi, f) in m.faces.enumerated() where fa[fi] {
                    let A = SIMD3<Double>(m.positions[Int(f.x)]), B = SIMD3<Double>(m.positions[Int(f.y)]), C = SIMD3<Double>(m.positions[Int(f.z)])
                    a += simd_length(simd_cross(B - A, C - A)) / 2
                    nf += 1
                }
                area = a * p.s * p.s
            }
            let s = ModelStats(size: n > 0 ? hi - lo : .zero, minZ: n > 0 ? lo.z : 0, maxZ: n > 0 ? hi.z : 0, vertices: n, faces: nf,
                               deleted: m.vertexCount - n, surfaceArea: area)
            await MainActor.run { self.stats = s }
        }
    }

    // MARK: Georeference

    func enableGeoreference() {
        if geo == nil {
            var g = Georeference()
            g.applyPin()
            geo = g
        }
    }

    func removeGeoreference() { geo = nil }

    func mapClicked(lat: Double, lon: Double) {
        guard var g = geo else { return }
        if let id = mapTarget, let i = g.controlPoints.firstIndex(where: { $0.id == id }) {
            g.controlPoints[i].lat = lat
            g.controlPoints[i].lon = lon
            if g.controlPoints[i].h == nil { g.controlPoints[i].h = g.origin.h }
            geo = g
            refitGeo()
        } else {
            g.origin.lat = lat
            g.origin.lon = lon
            if g.method == .pin { g.applyPin() }
            geo = g
        }
    }

    func setPin(lat: Double? = nil, lon: Double? = nil, h: Double? = nil, heading: Double? = nil) {
        guard var g = geo else { return }
        if let lat { g.origin.lat = lat }
        if let lon { g.origin.lon = lon }
        if let h { g.origin.h = h }
        if let heading { g.headingDegrees = heading }
        g.applyPin()
        geo = g
    }

    func addControlPoint() {
        enableGeoreference()
        guard var g = geo else { return }
        let cp = Georeference.ControlPoint(name: "GCP \(g.controlPoints.count + 1)")
        g.controlPoints.append(cp)
        geo = g
        mapTarget = cp.id
        tool = .controlPoint(cp.id)
    }

    func updateControlPoint(_ cp: Georeference.ControlPoint) {
        guard var g = geo, let i = g.controlPoints.firstIndex(where: { $0.id == cp.id }) else { return }
        g.controlPoints[i] = cp
        geo = g
        refitGeo()
    }

    func deleteControlPoint(_ id: UUID) {
        guard var g = geo else { return }
        g.controlPoints.removeAll { $0.id == id }
        geo = g
        refitGeo()
    }

    @Published var fitMessage: String?

    /// Re-fits the control points in the current world coordinates (they are stored model-local).
    func refitGeo() {
        guard var g = geo, g.method == .controlPoints || g.controlPoints.filter({ $0.modelPoint != nil && $0.lat != nil }).count >= (g.keepLevel ? 2 : 3) else {
            fitMessage = nil
            return
        }
        var tmp = g
        for i in tmp.controlPoints.indices { if let l = tmp.controlPoints[i].modelPoint { tmp.controlPoints[i].model = arr(world(l)) } }
        if let msg = tmp.fitControlPoints() {
            fitMessage = msg
            if g.method == .controlPoints { g.method = .pin; g.applyPin(); geo = g }
            return
        }
        for i in tmp.controlPoints.indices { tmp.controlPoints[i].model = g.controlPoints[i].model }
        g = tmp
        geo = g
        fitMessage = String(format: "Fitted %d points: RMS %.3f m, scale %.5f, heading %.2f°.",
                            g.controlPoints.filter { $0.residual != nil }.count, g.rms ?? 0, g.worldToENU.s, g.headingDegrees)
    }

    func setKeepLevel(_ on: Bool) {
        guard var g = geo else { return }
        g.keepLevel = on
        geo = g
        refitGeo()
    }

    /// Folds the control-point fit into the model: it becomes metric, levelled (if the fit is 3D) and north-up,
    /// so model coordinates are local east-north-up metres from the origin.
    func applyGeoreferenceToModel() {
        guard let g = geo else { return }
        let f = g.worldToENU
        applyWorld(f.R, scale: f.s, shift: f.T)
        metres = true
        done("The model is now in metres with X east, Y north and Z up (origin at the first control point).")
    }

    // MARK: Export

    private func exportModel(meshOnly: Bool) -> ExportModel? {
        guard let m = model else { return nil }
        let p = placement
        if m.kind == .mesh {
            var map = [Int32](repeating: -1, count: m.vertexCount)
            var out = ExportModel(positions: [])
            out.materials = m.materials
            for (fi, f) in m.faces.enumerated() where faceAlive[fi] {
                var g = SIMD3<UInt32>(0, 0, 0)
                for k in 0..<3 {
                    let v = Int(f[k])
                    if map[v] < 0 {
                        map[v] = Int32(out.positions.count)
                        out.positions.append(p.apply(SIMD3<Double>(m.positions[v])))
                        if !m.uvs.isEmpty { out.uvs.append(m.uvs[v]) }
                        if !m.colors.isEmpty { out.colors.append(m.colors[v]) }
                    }
                    g[k] = UInt32(map[v])
                }
                out.faces.append(g)
                if !m.faceMaterial.isEmpty { out.faceMaterial.append(m.faceMaterial[fi]) }
            }
            return out
        }
        if meshOnly { return nil }
        var out = ExportModel(positions: [])
        out.positions.reserveCapacity(m.vertexCount)
        for i in 0..<m.vertexCount where vertexAlive[i] {
            out.positions.append(p.apply(SIMD3<Double>(m.positions[i])))
            if !m.colors.isEmpty { out.colors.append(m.colors[i]) }
        }
        return out
    }

    func chooseExportFolder() {
        guard model != nil else { return }
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "Export Here"
        p.message = "Choose a folder; G-Model creates “\(name)_export” inside it."
        p.directoryURL = model?.source.deletingLastPathComponent()
        if p.runModal() == .OK, let u = p.url { export(to: u) }
    }

    func export(to parent: URL) {
        guard let m = model, let em = exportModel(meshOnly: false) else { return }
        let folder = parent.appendingPathComponent("\(name)_export", isDirectory: true)
        let formats = ExportFormat.allCases.filter { self.formats.contains($0) }
        let coords = coordinates.needsGeoreference && geo == nil ? CoordinateChoice.model : coordinates
        let place = placement
        let sourceOrigin = m.origin
        let geo = self.geo
        let budget = glbBudgetMB, maxTex = glbMaxTexture, sampleCount = cloudFromMeshPoints
        let base = name
        let wm = measurements.map { worldMeasurement($0) }
        let unit = self.unit, north = northOffset
        let isMetres = metres
        busy = true
        exportLog = []
        lastExportFolder = folder
        let log: @Sendable (String) -> Void = { s in Task { @MainActor in self.exportLog.append(s); self.status = s } }
        Task.detached(priority: .userInitiated) {
            var lines: [String] = []
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var extras: [String: Any] = ["units": isMetres ? "metres" : "model units (not scaled)", "up_axis_source": "Z (written as glTF Y-up)",
                                             "developed_by": "Aymen Aiblu"]
                if let g = geo {
                    extras["georeference"] = ["latitude": g.origin.lat, "longitude": g.origin.lon, "height_m": g.origin.h,
                                              "model_to_local_ENU_row_major": g.worldToENU.rowMajor4x4, "method": g.method.rawValue]
                }
                // Coordinate transform for formats that honour the choice.
                func point(_ p: SIMD3<Double>) -> SIMD3<Double> {
                    switch coords {
                    case .model: return p
                    case .source: return place.R.transpose * (p - place.T) / place.s + sourceOrigin
                    case .enu: return geo.map { $0.enu(p) } ?? p
                    case .utm: if let g = geo { let u = g.utm(p); return SIMD3(u.e, u.n, u.h) }; return p
                    }
                }
                func transform(_ e: ExportModel) -> ExportModel { coords == .model ? e : e.transformed(point) }
                // Point cloud for E57/XYZ when the model is a mesh: area-uniform samples coloured from the texture.
                var cloudCache: ExportModel?
                func cloud() -> ExportModel {
                    if let c = cloudCache { return c }
                    let c = em.isMesh ? MeshCloud.sample(em, count: sampleCount) : em
                    cloudCache = c
                    return c
                }
                for f in formats {
                    if f.meshOnly && !em.isMesh { lines.append("\(f.ext.uppercased()): skipped (needs a mesh)"); continue }
                    let url = folder.appendingPathComponent("\(base).\(f.ext)")
                    log("Writing \(url.lastPathComponent)…")
                    switch f {
                    case .glb:
                        let note = try Exporters.writeWebGLB(em, budgetMB: budget, maxTexture: maxTex, extras: extras, to: url) { s in log(s) }
                        lines.append("GLB: \(url.lastPathComponent) (\(note))")
                    case .obj:
                        try Exporters.writeOBJ(em, to: url)
                        lines.append("OBJ: \(url.lastPathComponent) + .mtl + textures folder (Y up)")
                    case .ply:
                        let t = transform(em)
                        try Exporters.writePLY(t, to: url, double: coords == .utm || coords == .source)
                        lines.append("PLY: \(url.lastPathComponent)\(coords == .utm || coords == .source ? " (double precision)" : "")")
                    case .stl:
                        try Exporters.writeSTL(em, to: url)
                        lines.append("STL: \(url.lastPathComponent) (model coordinates; STL stores single precision)")
                    case .e57:
                        let c = transform(cloud())
                        try Exporters.writeE57(c, name: base, to: url)
                        lines.append("E57: \(url.lastPathComponent) (\(c.positions.count.formatted()) points\(em.isMesh ? ", sampled from the mesh surface" : ""))")
                    case .xyz:
                        let c = transform(cloud())
                        try Exporters.writeXYZ(c, to: url)
                        lines.append("XYZ: \(url.lastPathComponent) (\(c.positions.count.formatted()) points)")
                    case .dxf:
                        let t = transform(em)
                        let ms = wm.map { w -> (name: String, points: [SIMD3<Double>], closed: Bool, label: String) in
                            let pts = w.p.map(point)
                            let label = w.summary(unit: unit, north: north, geo: geo).first.map { "\($0.0) \($0.1)" } ?? ""
                            return (w.name, pts, w.kind == .area, label)
                        }
                        try Exporters.writeDXF(t, measurements: ms, to: url)
                        lines.append("DXF: \(url.lastPathComponent) (layers MESH or POINTS, and MEASUREMENTS)")
                    case .usdz:
                        try Exporters.writeUSDZ(em, to: url)
                        lines.append("USDZ: \(url.lastPathComponent)")
                    }
                }
                // Measurements, georeference and a readme.
                if !wm.isEmpty {
                    var csv = "name,type,quantity,value\n"
                    for w in wm {
                        for (k, v) in w.summary(unit: unit, north: north, geo: geo) {
                            csv += "\"\(w.name)\",\(w.kind.rawValue),\"\(k)\",\"\(v)\"\n"
                        }
                    }
                    try csv.write(to: folder.appendingPathComponent("measurements.csv"), atomically: true, encoding: .utf8)
                    lines.append("Measurements: measurements.csv")
                }
                if let g = geo {
                    try Exporters.georeferenceJSON(g, name: base).write(to: folder.appendingPathComponent("georeference.json"))
                    try Exporters.cesiumSnippet(glbName: "\(base).glb", geo: g).write(to: folder.appendingPathComponent("cesium-snippet.html"), atomically: true, encoding: .utf8)
                    try Exporters.kml(name: base, geo: g).write(to: folder.appendingPathComponent("\(base).kml"), atomically: true, encoding: .utf8)
                    lines.append("Georeference: georeference.json, cesium-snippet.html, \(base).kml")
                }
                let readme = ExportReadme.text(name: base, lines: lines, coords: coords, georeferenced: geo != nil, metres: isMetres,
                                               source: m.source.lastPathComponent)
                try readme.write(to: folder.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
                let finished = lines
                await MainActor.run {
                    self.done("Exported \(formats.map { $0.ext.uppercased() }.joined(separator: ", ")) to \(folder.lastPathComponent) (\(coords.rawValue.lowercased())).")
                    self.exportLog = finished
                    self.status = "Writing the method report…"
                    if let r = MethodReport.writeExportReport(self, folder: folder, files: finished, coordinates: coords) {
                        self.exportLog.append("Report: \(r.lastPathComponent) and \(r.deletingPathExtension().lastPathComponent).html")
                        self.lastReport = r
                    }
                    self.busy = false
                    self.status = "Exported to \(folder.lastPathComponent)."
                    self.saveSidecar(quiet: true)
                }
            } catch {
                let partial = lines
                await MainActor.run {
                    self.busy = false
                    self.exportLog = partial + ["ERROR: \(error.localizedDescription)"]
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func revealExport() {
        if let f = lastExportFolder { NSWorkspace.shared.activateFileViewerSelecting([f]) }
    }

    // MARK: Saving edits (sidecar next to the model)

    struct Sidecar: Codable {
        var app = "\(AppInfo.name) — \(AppInfo.credit)"
        var placement: Similarity
        var metres: Bool
        var measurements: [Measurement]
        var georeference: Georeference?
        var deletedVertexRuns: [[Int]]   // [start, length]
        var vertexCount: Int
        var history: [String]?
    }

    var sidecarURL: URL? { model.map { $0.source.appendingPathExtension("gmodel.json") } }

    static func runs(_ alive: [Bool]) -> [[Int]] {
        var out: [[Int]] = []
        var i = 0
        while i < alive.count {
            if !alive[i] {
                let s = i
                while i < alive.count && !alive[i] { i += 1 }
                out.append([s, i - s])
            } else { i += 1 }
        }
        return out
    }

    func saveSidecar(quiet: Bool = false) {
        guard let url = sidecarURL else { return }
        let s = Sidecar(placement: placement, metres: metres, measurements: measurements, georeference: geo,
                        deletedVertexRuns: Self.runs(vertexAlive), vertexCount: vertexAlive.count, history: history)
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(s).write(to: url)
            if !quiet { status = "Edits saved next to the model (\(url.lastPathComponent))." }
        } catch {
            if !quiet { self.error = "Could not save edits: \(error.localizedDescription)" }
        }
    }

    private func loadSidecar() -> Bool {
        guard let url = sidecarURL, let m = model, let d = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(Sidecar.self, from: d), s.vertexCount == m.vertexCount else { return false }
        placement = s.placement
        metres = s.metres
        measurements = s.measurements
        geo = s.georeference
        if let h = s.history, !h.isEmpty { history = h + [history.last ?? ""].filter { !$0.isEmpty } }
        for r in s.deletedVertexRuns where r.count == 2 {
            for i in r[0]..<min(m.vertexCount, r[0] + r[1]) { vertexAlive[i] = false }
        }
        if m.kind == .mesh {
            for (fi, f) in m.faces.enumerated() where !vertexAlive[Int(f.x)] || !vertexAlive[Int(f.y)] || !vertexAlive[Int(f.z)] {
                faceAlive[fi] = false
            }
        }
        deletedCount = vertexAlive.filter { !$0 }.count
        return true
    }
}

/// Area-uniform point sampling of a textured mesh (for E57 / XYZ point-cloud exports of meshes).
enum MeshCloud {
    static func sample(_ m: ExportModel, count: Int, seed: UInt64 = 7) -> ExportModel {
        let nt = m.faces.count
        guard nt > 0 else { return m }
        let tex: [MeshSampler.Texture?] = m.materials.map { $0.texture.flatMap(MeshSampler.loadTexture) }
        var cum = [Double](repeating: 0, count: nt)
        var total = 0.0
        for (i, f) in m.faces.enumerated() {
            let a = m.positions[Int(f.x)], b = m.positions[Int(f.y)], c = m.positions[Int(f.z)]
            total += simd_length(simd_cross(b - a, c - a)) / 2
            cum[i] = total
        }
        guard total > 0 else { return m }
        var rng = SplitMix(seed: seed)
        func unit() -> Double { Double(rng.next() >> 11) / Double(1 << 53) }
        var out = ExportModel(positions: [])
        out.positions.reserveCapacity(count)
        out.colors.reserveCapacity(count)
        let gray = SIMD3<UInt8>(200, 200, 200)
        for _ in 0..<count {
            let r = unit() * total
            var lo = 0, hi = nt - 1
            while lo < hi { let mid = (lo + hi) / 2; if cum[mid] < r { lo = mid + 1 } else { hi = mid } }
            let f = m.faces[lo]
            let a = m.positions[Int(f.x)], b = m.positions[Int(f.y)], c = m.positions[Int(f.z)]
            let r1 = unit().squareRoot(), r2 = unit()
            let wa = 1 - r1, wb = r1 * (1 - r2), wc = r1 * r2
            out.positions.append(a * wa + b * wb + c * wc)
            let k = m.material(of: lo)
            if !m.uvs.isEmpty, k < tex.count, let t = tex[k] {
                let uv = m.uvs[Int(f.x)] * Float(wa) + m.uvs[Int(f.y)] * Float(wb) + m.uvs[Int(f.z)] * Float(wc)
                out.colors.append(t.color(uv))
            } else if !m.colors.isEmpty {
                let ca = SIMD3<Double>(m.colors[Int(f.x)]), cb = SIMD3<Double>(m.colors[Int(f.y)]), cc = SIMD3<Double>(m.colors[Int(f.z)])
                let col = ca * wa + cb * wb + cc * wc
                out.colors.append(SIMD3(UInt8(clamping: Int(col.x)), UInt8(clamping: Int(col.y)), UInt8(clamping: Int(col.z))))
            } else {
                out.colors.append(gray)
            }
        }
        return out
    }
}

enum ExportReadme {
    static func text(name: String, lines: [String], coords: CoordinateChoice, georeferenced: Bool, metres: Bool, source: String) -> String {
        """
        \(name) — exported by \(AppInfo.name) (\(AppInfo.credit))
        Source: \(source)
        Units: \(metres ? "metres" : "model units (the model was not scaled; set a real length in G-Model's Measure panel)")
        Axes: Z up in PLY, STL, E57, XYZ and DXF. Y up in GLB, OBJ and USDZ (their standard).
        Coordinates for PLY, E57, XYZ and DXF: \(georeferenced ? coords.rawValue : CoordinateChoice.model.rawValue)

        Files
        \(lines.map { "  " + $0 }.joined(separator: "\n"))

        Which file for which program
          Web page / GitHub: the .glb (sized for GitHub's 25 MB browser upload). Show it with <model-viewer> or CesiumJS
            (cesium-snippet.html places it on the globe when the model is georeferenced).
          Blender: File › Import › glTF 2.0 (.glb) — or OBJ, PLY, USDZ.
          ArchiCAD: File › Interoperability › Point Cloud… for the .e57 or .xyz; File › Interoperability › Merge or
            Import 3D model for the .stl; the .dxf opens as 3D faces with the measurements on their own layer.
          AutoCAD / Rhino: the .dxf (3D faces) or .stl.
          CloudCompare / MeshLab: .ply or .e57.
        """
    }
}
