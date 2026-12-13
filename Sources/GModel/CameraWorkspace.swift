import Foundation
import SwiftUI
import AppKit
import ImageIO
import simd

/// The cameras workspace of the Alignment tab: photos floating around the model, look-through with a
/// photo/model blend, control points (model ↔ photo) with an instant pose estimate, and camera calibration.
extension AlignmentState {
    func resetWorkspace() {
        cameras = SceneCameras()
        placed = [:]
        controlPoints = []
        selectedCP = nil
        pnpInfo = [:]
        thumbs = [:]
        displayModel = nil
        if lookThrough { scene3D.exitLookThrough() }
        lookThrough = false
        scene3D.setModel(nil, flipV: true, shaded: false)
        scene3D.setCameras([], origin: .zero, depth: 1, showPhotos: false)
        scene3D.onCameraPick = { [weak self] name in self?.select(name) }
        scene3D.onPick = { [weak self] w in self?.picked3D(w) }
        sceneMessage = ""
    }

    /// Place photos on any model (PLY, E57, OBJ, USDZ…) by control points, without a G-Model run.
    func openStandalone() {
        let m = NSOpenPanel()
        m.message = "Choose the model (point cloud or mesh) to place photos on"
        m.prompt = "Choose Model"
        guard m.runModal() == .OK, let model = m.url else { return }
        // A model from a G-Model run opens with its own photos and cameras.
        if Alignment.locateRun(model) != nil { open(model); return }
        openStandalone(model: model)
    }

    func openStandalone(model: URL) {
        let f = NSOpenPanel()
        f.canChooseFiles = false
        f.canChooseDirectories = true
        f.message = "Choose the folder of photos to place on \(model.lastPathComponent)"
        f.prompt = "Choose Photos"
        f.directoryURL = model.deletingLastPathComponent()
        guard f.runModal() == .OK, let photos = f.url else { return }
        do {
            project = try Alignment.standalone(model: model, photos: photos)
            error = nil
            excluded = []
            ties = []
            leftImage = nil
            rightImage = nil
            lastResult = nil
            resetWorkspace()
            displayChoice = .file
            review()
            loadScene()
            mode = .controlPoints
        } catch {
            self.error = error.localizedDescription
        }
    }

    var isColmap: Bool { project?.kind == .colmap }

    var manualFile: URL? {
        guard let p = project else { return nil }
        if p.kind == .standalone, let m = p.modelFile { return m.appendingPathExtension("cameras.json") }
        return p.runFolder.appendingPathComponent("control_points.json")
    }

    func saveManual() {
        guard let u = manualFile else { return }
        let file = ManualCameras(controlPoints: controlPoints, placed: Array(placed.values).sorted { $0.name < $1.name })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(file) { try? d.write(to: u) }
    }

    private func loadManual() {
        guard let u = manualFile, let d = try? Data(contentsOf: u), let m = try? JSONDecoder().decode(ManualCameras.self, from: d) else { return }
        controlPoints = m.controlPoints
        placed = Dictionary(m.placed.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Loading

    func loadScene() {
        guard let p = project else { return }
        loadManual()
        switch p.kind {
        case .colmap:
            if let m = p.cameraModel {
                do { cameras = try ColmapModelReader.read(m) } catch { sceneMessage = error.localizedDescription }
            }
            displayChoice = p.densePLY != nil ? .dense : .sparse
        case .objectCapture:
            if let d = try? Data(contentsOf: p.work.appendingPathComponent("poses.json")),
               let oc = try? JSONDecoder().decode(ObjectCapturePoses.self, from: d) {
                cameras = oc.cameras(imagesFolder: p.input.imagesFolder)
            }
            displayChoice = .mesh
        case .standalone:
            displayChoice = .file
        }
        loadThumbnails()
        loadDisplay()
    }

    func displayURL(_ c: DisplayChoice) -> URL? {
        guard let p = project else { return nil }
        switch (p.kind, c) {
        case (.standalone, _): return p.modelFile
        case (.colmap, .dense): return p.densePLY
        case (.colmap, .mesh): return p.meshOBJ
        case (.objectCapture, .mesh): return ColmapOpenMVS.newest(in: p.work.appendingPathComponent("model_obj", isDirectory: true), suffix: ".obj")
        case (.objectCapture, .dense):
            let u = p.work.appendingPathComponent("point_cloud_sampled.ply")
            return FileManager.default.fileExists(atPath: u.path) ? u : nil
        default: return nil
        }
    }

    var availableDisplays: [DisplayChoice] {
        guard let p = project else { return [] }
        if p.kind == .standalone { return [.file] }
        var out: [DisplayChoice] = []
        if displayURL(.dense) != nil { out.append(.dense) }
        if displayURL(.mesh) != nil { out.append(.mesh) }
        if p.kind == .colmap && !cameras.points.isEmpty { out.append(.sparse) }
        return out
    }

    func loadDisplay() {
        guard let p = project else { return }
        loadingModel = true
        if lookThrough { scene3D.exitLookThrough(); lookThrough = false }
        let choice = displayChoice
        let url = displayURL(choice)
        let sparse = (cameras.points, cameras.pointColors)
        let runFolder = p.work
        Task.detached(priority: .userInitiated) {
            var model: ModelData?
            var err: String?
            if choice == .sparse || url == nil {
                if !sparse.0.isEmpty {
                    let r = E57Reader.Result(positions: sparse.0, colors: sparse.1, total: sparse.0.count, scans: 1)
                    model = ModelData.cloud(runFolder.appendingPathComponent("sparse"), r)
                } else { err = "No model to show for this run." }
            } else if let u = url {
                do {
                    if u.pathExtension.lowercased() == "ply", (PLY.headerCounts(u)?.faces ?? 0) == 0 {
                        let c = try PLY.read(u, maxPoints: PointBudget.display)
                        model = ModelData(kind: .cloud, source: u, positions: c.positions, colors: c.colors, sourceCount: c.sourceCount)
                    } else {
                        model = try ModelData.load(u)
                    }
                } catch { err = error.localizedDescription }
            }
            let loaded = model, message = err
            await MainActor.run {
                self.loadingModel = false
                guard let m = loaded else { self.sceneMessage = message ?? "Could not load the model."; return }
                self.installDisplay(m, frameOf: url ?? runFolder.appendingPathComponent("colmap_openmvs/sparse"))
            }
        }
    }

    private func installDisplay(_ m: ModelData, frameOf url: URL) {
        displayModel = m
        // Same up-axis rule as the Model tab: COLMAP frame → −Y up; Y-up mesh files → turned to Z-up.
        var placement = WorkspaceState.initialPlacement(url).0
        if project?.kind == .colmap {
            placement = Similarity()
            placement.R = WorkspaceState.rotation(axis: 0, degrees: -90)
        }
        displayPlacement = placement
        scene3D.setBackground(NSColor(background))
        scene3D.setModel(m, flipV: UserDefaults.standard.object(forKey: "flipTextureV") as? Bool ?? true, shaded: false)
        scene3D.updateVisibility(vertexAlive: [Bool](repeating: true, count: m.vertexCount), faceAlive: [Bool](repeating: true, count: m.faceCount))
        scene3D.setPlacement(placement)
        let (lo, hi) = m.bounds()
        sceneExtent = Double(simd_length(hi - lo))
        let world = worldPoints(m)
        scene3D.setAxes(show: false, grid: true, extent: max(world.radius, 1e-3) * 1.2)
        scene3D.setView(.iso, center: world.center, radius: world.radius, orthographic: false)
        refreshCameraNodes()
        refreshMarks()
        sceneMessage = "\(m.kind == .mesh ? "\(m.faceCount.formatted()) faces" : "\(m.vertexCount.formatted()) points") · \(displayCameras().count) cameras"
    }

    private func worldPoints(_ m: ModelData) -> (center: SIMD3<Double>, radius: Double) {
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        let step = max(1, m.vertexCount / 100_000)
        var i = 0
        while i < m.vertexCount {
            let w = displayPlacement.apply(SIMD3<Double>(m.positions[i]))
            lo = simd_min(lo, w); hi = simd_max(hi, w)
            i += step
        }
        return ((lo + hi) / 2, simd_length(hi - lo) / 2)
    }

    func applyBackground() {
        scene3D.setBackground(NSColor(background))
        if let m = displayModel { scene3D.setAxes(show: false, grid: true, extent: max(worldPoints(m).radius, 1e-3) * 1.2) }
    }

    private func loadThumbnails() {
        guard let p = project else { return }
        let urls = p.input.images
        Task.detached(priority: .utility) {
            var out: [String: NSImage] = [:]
            for u in urls {
                guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                      let t = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                            kCGImageSourceThumbnailMaxPixelSize: 320,
                                                                            kCGImageSourceCreateThumbnailWithTransform: false] as CFDictionary) else { continue }
                out[u.lastPathComponent] = NSImage(cgImage: t, size: NSSize(width: t.width, height: t.height))
            }
            let thumbs = out
            await MainActor.run {
                self.thumbs = thumbs
                self.refreshCameraNodes()
                self.objectWillChange.send()
            }
        }
    }

    // MARK: Cameras

    /// Registered cameras plus photos placed by control points (placed ones shown in saffron).
    func displayCameras() -> [CameraPose] {
        var out = cameras.poses
        let names = Set(out.map { $0.name })
        for (n, p) in placed where !names.contains(n) { out.append(p) }
        if onePer360Shot, let rig = project?.input.rig {
            let others = Set(rig.views.dropFirst().map { $0.prefix })
            out = out.filter { !others.contains(String($0.name.prefix(4))) }
        }
        return out
    }

    func pose(for name: String?) -> CameraPose? {
        guard let n = name else { return nil }
        return cameras.pose(named: n) ?? placed[n]
    }

    func refreshCameraNodes() {
        guard let m = displayModel else { return }
        let sel = leftImage
        let cams = displayCameras().map { p -> ModelSceneController.DisplayCamera in
            let color: NSColor = p.name == sel ? ModelSceneController.saffron
                : (p.source == .manual ? NSColor.systemOrange : NSColor(calibratedWhite: 0.85, alpha: 1))
            return .init(name: p.name, pose: p, color: color, thumbnail: thumbs[p.name])
        }
        scene3D.setCameras(cams, origin: m.origin, depth: max(sceneExtent, 1e-3) * 0.035 * cameraSize, showPhotos: showPhotos)
    }

    func select(_ name: String) {
        leftImage = name
        refreshCameraNodes()
        if lookThrough { look() }
    }

    func toggleLookThrough() {
        if lookThrough {
            scene3D.exitLookThrough()
            lookThrough = false
        } else {
            look()
        }
    }

    func look() {
        guard let m = displayModel, let p = pose(for: leftImage) else {
            sceneMessage = "This photo has no camera yet. Register it, or place it with 6+ control points."
            return
        }
        scene3D.lookThrough(p, origin: m.origin, extent: max(sceneExtent, 1e-3))
        lookThrough = true
    }

    // MARK: Control points

    func addControlPoint() {
        let cp = ControlPoint(name: "C\(controlPoints.count + 1)")
        controlPoints.append(cp)
        selectedCP = cp.id
        mode = .controlPoints
    }

    func deleteControlPoint(_ id: UUID) {
        controlPoints.removeAll { $0.id == id }
        if selectedCP == id { selectedCP = controlPoints.last?.id }
        updatePlacements()
    }

    /// A click on the model in control-point mode: sets the model point of the selected control point
    /// (or starts a new one when the selected one already has its model point).
    func picked3D(_ w: SIMD3<Double>?) {
        guard mode == .controlPoints, let w, let m = displayModel else { return }
        let p = displayPlacement
        let local = p.R.transpose * (w - p.T) / p.s
        let raw = local + m.origin
        if selectedCP == nil || controlPoints.first(where: { $0.id == selectedCP })?.xyz != nil { addControlPoint() }
        guard let i = controlPoints.firstIndex(where: { $0.id == selectedCP }) else { return }
        controlPoints[i].xyz = [raw.x, raw.y, raw.z]
        updatePlacements()
    }

    /// A click in a photo: tie point or control point depending on the mode.
    func clickPhoto(_ name: String, at px: CGPoint) {
        switch mode {
        case .navigate:
            return
        case .tiePoints:
            mark(image: name, at: px)
        case .controlPoints:
            // Mark the selected control point here, or start a new one if it is already marked in this photo.
            if selectedCP == nil || controlPoints.first(where: { $0.id == selectedCP })?.marks[name] != nil { addControlPoint() }
            guard let i = controlPoints.firstIndex(where: { $0.id == selectedCP }) else { return }
            controlPoints[i].marks[name] = [Double(px.x), Double(px.y)]
            updatePlacements()
        }
    }

    func controlPointsIn(_ photo: String) -> [ControlPoint] {
        controlPoints.filter { $0.point != nil && $0.marks[photo] != nil }
    }

    /// Re-estimates the pose of every photo with 6+ complete control points that COLMAP has not registered.
    func updatePlacements() {
        var photos = Set<String>()
        for cp in controlPoints { for k in cp.marks.keys { photos.insert(k) } }
        for photo in photos where cameras.pose(named: photo) == nil {
            let cps = controlPointsIn(photo)
            guard cps.count >= 6, let url = project?.input.images.first(where: { $0.lastPathComponent == photo }) else {
                placed[photo] = nil
                pnpInfo[photo] = nil
                continue
            }
            // Focal length: the COLMAP camera's EXIF prior, else EXIF, else estimated from the points.
            var intr: CameraIntrinsics?
            var known = false
            if isColmap, let p = project, let db = try? ColmapDB(p.database), let c = db.camera(forImage: photo) {
                intr = c.0
                known = c.prior
            }
            if intr == nil, let e = CameraIntrinsics.fromEXIF(url) { intr = e.0; known = e.known }
            guard var K = intr else { continue }
            let X = cps.compactMap { $0.point }
            let x = cps.compactMap { cp in cp.marks[photo].map { SIMD2($0[0], $0[1]) } }
            guard let r = CameraPnP.solve(world: X, pixels: x, cx: K.cx, cy: K.cy, focal: known ? K.fx : nil) else { continue }
            K = CameraIntrinsics(model: "PINHOLE", width: K.width, height: K.height, params: [r.focal, r.focal, K.cx, K.cy])
            placed[photo] = CameraPose.from(R: r.R, t: r.t, name: photo, source: .manual, intrinsics: K)
            pnpInfo[photo] = r
        }
        saveManual()
        refreshCameraNodes()
        refreshMarks()
        if lookThrough { look() }
    }

    /// Reprojection residual of a control point in a photo that has a camera (registered or placed).
    func residual(_ cp: ControlPoint, in photo: String) -> Double? {
        guard let X = cp.point, let m = cp.marks[photo], let pose = pose(for: photo), let u = pose.project(X) else { return nil }
        return simd_length(u - SIMD2(m[0], m[1]))
    }

    func refreshMarks() {
        guard let m = displayModel else { return }
        let p = displayPlacement
        let marks = controlPoints.compactMap { cp -> (SIMD3<Double>, String)? in
            guard let X = cp.point else { return nil }
            return (p.apply(X - m.origin), cp.name)
        }
        scene3D.setOverlays([], pending: [], marks: marks, extent: max(sceneExtent * p.s / 2, 1e-3))
    }

    /// Unregistered photos that have enough control points to try in COLMAP.
    var photosReadyToRegister: [String] {
        var out = Set<String>()
        for cp in controlPoints where cp.point != nil { for k in cp.marks.keys where cameras.pose(named: k) == nil { out.insert(k) } }
        return out.filter { controlPointsIn($0).count >= 6 }.sorted()
    }

    func registerWithControlPoints() {
        let photos = photosReadyToRegister
        guard isColmap, !photos.isEmpty else { return }
        var cps: [(xyz: SIMD3<Double>, photo: String, pixel: SIMD2<Double>)] = []
        for photo in photos {
            for cp in controlPointsIn(photo) {
                if let X = cp.point, let m = cp.marks[photo] { cps.append((X, photo, SIMD2(m[0], m[1]))) }
            }
        }
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in cameras.points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let tol = max(simd_length(hi - lo) * 0.01, 1e-6)
        let (ties, linked) = Alignment.controlPointTies(cps, cameras: cameras, tolerance: tol)
        guard linked >= 6 else {
            error = "Only \(linked) of \(cps.count) control points are near a sparse point of the model. Pick sharp features (corners, edges) that appear in several photos, or show the sparse points while picking."
            return
        }
        run(.controlPoints(ties, photos: photos))
    }

    // MARK: Lists

    var listedImages: [Alignment.ImageInfo] {
        var list = images
        switch imageFilter {
        case 1: list = list.filter { pose(for: $0.name) != nil }
        case 2: list = list.filter { pose(for: $0.name) == nil }
        default: break
        }
        switch imageSort {
        case 1: list.sort { (pose(for: $0.name)?.observations ?? $0.observations) > (pose(for: $1.name)?.observations ?? $1.observations) }
        case 2: list.sort { ($0.meanError ?? 99) > ($1.meanError ?? 99) }
        default: break
        }
        return list
    }

    struct CalibrationGroup: Identifiable {
        var id: Int
        var intrinsics: CameraIntrinsics
        var images: [String]
    }

    var calibrationGroups: [CalibrationGroup] {
        var g: [Int: CalibrationGroup] = [:]
        for p in cameras.poses {
            let k = p.cameraID ?? -1
            if g[k] == nil { g[k] = CalibrationGroup(id: k, intrinsics: p.intrinsics, images: []) }
            g[k]?.images.append(p.name)
        }
        return g.values.sorted { $0.images.count > $1.images.count }
    }
}
