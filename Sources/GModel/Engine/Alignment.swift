import Foundation
import simd

/// Re-running COLMAP on an existing G-Model run: review which images were registered, exclude images,
/// re-match with relaxed settings, add photos to a model, or join separate models with manual tie points.
/// Every re-run writes a new folder (align_<date>) next to the original run; the original is never changed.
enum Alignment {
    struct Project {
        enum Kind { case colmap, objectCapture, standalone }
        var kind: Kind = .colmap
        var modelFile: URL?         // standalone: the model the photos are placed on
        var runFolder: URL          // run_<date> folder (or any folder holding colmap_openmvs)
        var work: URL               // colmap_openmvs
        var database: URL
        var sparse: URL
        var input: InputSet
        var models: [URL]           // numbered models, largest first
        /// Object Capture run made before G-Model saved camera poses: the cameras must be computed once.
        var posesMissing = false
        /// The model the dense cloud and mesh were built from (levelled copy when available): cameras and
        /// control points use it, so they sit exactly on the dense results.
        var cameraModel: URL? {
            let aligned = work.appendingPathComponent("sparse_aligned", isDirectory: true)
            if FileManager.default.fileExists(atPath: aligned.appendingPathComponent("images.bin").path) { return aligned }
            return models.first
        }
        var densePLY: URL? {
            let u = work.appendingPathComponent("dense/scene_dense.ply")
            return FileManager.default.fileExists(atPath: u.path) ? u : nil
        }
        var meshOBJ: URL? { ColmapOpenMVS.newest(in: work.appendingPathComponent("dense", isDirectory: true), suffix: ".obj") }
    }

    struct ImageInfo: Identifiable, Hashable {
        var id: String { name }
        var name: String
        var url: URL
        var model: Int?             // index into Project.models (0 = largest); nil = not registered
        var observations = 0
        var meanError: Double?
        var width = 0
        var height = 0
    }

    enum Action: Equatable {
        case rerun(excluded: Set<String>)
        case relaxed
        case addPhotos([URL])
        case tiePoints([[ColmapDB.Mark]])
        /// Control points (model point ↔ pixel) linked to the sparse tracks, for the named photos.
        case controlPoints([[ColmapDB.Mark]], photos: [String])
        /// Bundle adjustment that also refines focal length, principal point and distortion.
        case refineCalibration
        /// A COLMAP alignment of the project's photos from scratch (for Object Capture runs and other models), so that
        /// tie points, control-point registration and calibration can be used.
        case colmapAlign
        /// Object Capture again on the same photos and settings: model and cameras from one session.
        case rebuild

        var title: String {
            switch self {
            case .rerun: return "Re-run without excluded images"
            case .relaxed: return "Automatic re-alignment (guided matching, relaxed thresholds)"
            case .addPhotos(let u): return "Add \(u.count) photos to the model"
            case .tiePoints(let t): return "Re-align with \(t.count) manual tie points"
            case .controlPoints(let t, let photos): return "Register \(photos.count) photo\(photos.count == 1 ? "" : "s") with \(t.count) control points"
            case .refineCalibration: return "Refine camera calibration (bundle adjustment)"
            case .colmapAlign: return "Align the photos with COLMAP"
            case .rebuild: return "Rebuild with Object Capture (model and cameras together)"
            }
        }
    }

    // MARK: Open

    /// Any model (PLY, E57, OBJ…) with a folder of photos to place on it by control points.
    static func standalone(model: URL, photos: URL) throws -> Project {
        let input = try InputSet.scan(photos)
        let dir = model.deletingLastPathComponent()
        return Project(kind: .standalone, modelFile: model, runFolder: dir, work: dir, database: dir.appendingPathComponent("none.db"),
                       sparse: dir.appendingPathComponent("none"), input: input, models: [])
    }

    /// The G-Model run behind a file or folder: a run folder itself, or any file or folder inside one (a model in
    /// run_…/object_capture/model_obj/, the colmap_openmvs folder…). Also says which engine the file came from.
    static func locateRun(_ url: URL) -> (folder: URL, prefer: Project.Kind?)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        _ = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        var dir = isDir.boolValue ? url : url.deletingLastPathComponent()
        let path = url.standardizedFileURL.path
        let prefer: Project.Kind? = path.contains("/\(Engine.objectCapture.folderName)") ? .objectCapture
            : (path.contains("/\(Engine.colmapOpenMVS.folderName)") ? .colmap : nil)
        for _ in 0..<5 {
            let hasReport = fm.fileExists(atPath: dir.appendingPathComponent("report.json").path)
            let hasColmap = fm.fileExists(atPath: dir.appendingPathComponent(Engine.colmapOpenMVS.folderName).appendingPathComponent("database.db").path)
            let hasOC = fm.fileExists(atPath: dir.appendingPathComponent(Engine.objectCapture.folderName).path)
            if hasReport || hasColmap || hasOC { return (dir, prefer) }
            let up = dir.deletingLastPathComponent()
            if up.path == dir.path { break }
            dir = up
        }
        return nil
    }

    static func open(_ folder: URL, prefer: Project.Kind? = nil) throws -> Project {
        let fm = FileManager.default
        var candidates = [folder, folder.appendingPathComponent(Engine.colmapOpenMVS.folderName)]
        if folder.lastPathComponent == "sparse" { candidates.append(folder.deletingLastPathComponent()) }
        let colmapWork = candidates.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("database.db").path) })
        let ocWork = [folder.appendingPathComponent(Engine.objectCapture.folderName), folder].first { u in
            fm.fileExists(atPath: u.appendingPathComponent("poses.json").path)
                || fm.fileExists(atPath: u.appendingPathComponent("model_obj").path)
                || fm.fileExists(atPath: u.appendingPathComponent("model.usdz").path)
        }
        var kind = Project.Kind.colmap
        var workFound: URL?
        if prefer == .objectCapture, let oc = ocWork { workFound = oc; kind = .objectCapture }
        else if let c = colmapWork { workFound = c }
        else if let oc = ocWork { workFound = oc; kind = .objectCapture }
        guard let work = workFound else {
            throw GModelError.noModel("This is not a G-Model run (no COLMAP or Object Capture results inside). To place photos on a model made elsewhere, use Place Photos on a Model.")
        }
        let runFolder = [Engine.colmapOpenMVS.folderName, Engine.objectCapture.folderName].contains(work.lastPathComponent) ? work.deletingLastPathComponent() : work
        // Image folder: from the report (G-Model 1.1 records it per engine; 1.0 records the input folder).
        var imageRoot: URL?
        if let d = try? Data(contentsOf: runFolder.appendingPathComponent("report.json")),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let engines = obj["engines"] as? [[String: Any]] {
                for e in engines {
                    if let s = e["settings"] as? [String: String], let f = s["image folder"] { imageRoot = URL(fileURLWithPath: f) }
                }
            }
            if imageRoot == nil, let f = obj["inputFolder"] as? String { imageRoot = URL(fileURLWithPath: f) }
        }
        guard let root = imageRoot, fm.fileExists(atPath: root.path) else {
            throw GModelError.noModel("The run's image folder could not be found (it may have moved). Re-run reconstruction from the Reconstruct tab.")
        }
        let input = try InputSet.scan(root)
        let sparse = work.appendingPathComponent("sparse", isDirectory: true)
        let models = modelFolders(sparse)
        var p = Project(kind: kind, runFolder: runFolder, work: work, database: work.appendingPathComponent("database.db"), sparse: sparse,
                        input: input, models: kind == .colmap ? models : [])
        p.posesMissing = kind == .objectCapture && !fm.fileExists(atPath: work.appendingPathComponent("poses.json").path)
        return p
    }

    /// The model file of an Object Capture run (the OBJ, else the sampled cloud).
    static func objectCaptureModel(_ p: Project) -> URL? {
        if let obj = ColmapOpenMVS.newest(in: p.work.appendingPathComponent("model_obj", isDirectory: true), suffix: ".obj") { return obj }
        let ply = p.work.appendingPathComponent("point_cloud_sampled.ply")
        return FileManager.default.fileExists(atPath: ply.path) ? ply : nil
    }

    /// Numbered models (or the folder itself when it holds a model), largest first.
    static func modelFolders(_ sparse: URL) -> [URL] {
        var m = ColmapModel.modelFolders(in: sparse)
        if m.isEmpty, FileManager.default.fileExists(atPath: sparse.appendingPathComponent("images.bin").path) { m = [sparse] }
        return m.sorted { (ColmapModel.registeredImages($0) ?? 0) > (ColmapModel.registeredImages($1) ?? 0) }
    }

    // MARK: Review

    /// Registration of every input image, read directly from each COLMAP model (no COLMAP needed).
    static func review(_ p: Project, ctx: PipelineContext) async throws -> [ImageInfo] {
        var byName: [String: ImageInfo] = [:]
        for u in p.input.images {
            var info = ImageInfo(name: u.lastPathComponent, url: u)
            if let s = ImageSurvey.info(u) { info.width = s.width; info.height = s.height }
            byName[info.name] = info
        }
        for (mi, model) in p.models.enumerated() {
            ctx.step("Read model \(mi + 1) of \(p.models.count)", .running, 0, "")
            let sc = try ColmapModelReader.read(model, model: mi)
            for pose in sc.poses {
                var info = byName[pose.name] ?? ImageInfo(name: pose.name, url: p.input.imagesFolder.appendingPathComponent(pose.name))
                if info.model != nil { continue }      // keep the larger model's entry
                info.model = mi
                info.observations = pose.observations ?? 0
                info.meanError = pose.meanError
                byName[pose.name] = info
            }
            ctx.step("Read model \(mi + 1) of \(p.models.count)", .done, 0, "\(sc.poses.count) images")
            ctx.progress(Double(mi + 1) / Double(max(1, p.models.count)))
        }
        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    struct ParsedImage { var name: String; var points: [Int64] }

    static func parseImages(_ url: URL) -> [ParsedImage] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [ParsedImage] = []
        var header: [Substring]?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("#") { continue }
            if let h = header {
                // POINTS2D: X Y POINT3D_ID triples
                let f = line.split(separator: " ")
                var ids: [Int64] = []
                var k = 2
                while k < f.count {
                    if let id = Int64(f[k]), id >= 0 { ids.append(id) }
                    k += 3
                }
                if h.count >= 10 { out.append(ParsedImage(name: h[9...].joined(separator: " "), points: ids)) }
                header = nil
            } else {
                let f = line.split(separator: " ")
                if f.count >= 10 { header = f }
            }
        }
        return out
    }

    /// point id → reprojection error
    static func pointErrors(_ url: URL) -> [Int64: Double] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [Int64: Double] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: " ", maxSplits: 8)
            if f.count >= 8, let id = Int64(f[0]), let e = Double(f[7]) { out[id] = e }
        }
        return out
    }

    // MARK: Control points → COLMAP links

    /// For each control point (a model point in the COLMAP frame and a pixel in a photo), the nearest sparse
    /// 3D point within `tolerance` and up to four of its track keypoints become a tie: [photo pixel, track keypoints].
    /// Tested with pycolmap (validation/cameras-and-control-points): an unmatched photo registered within
    /// 0.15–0.5% of the scene size from 6–12 control points.
    static func controlPointTies(_ cps: [(xyz: SIMD3<Double>, photo: String, pixel: SIMD2<Double>)], cameras sc: SceneCameras,
                                 tolerance: Double) -> (ties: [[ColmapDB.Mark]], linked: Int) {
        var ties: [[ColmapDB.Mark]] = []
        for cp in cps {
            var best = -1, bd = Double.greatestFiniteMagnitude
            for (i, p) in sc.points.enumerated() {
                let d = simd_length_squared(p - cp.xyz)
                if d < bd { bd = d; best = i }
            }
            guard best >= 0, bd.squareRoot() <= tolerance else { continue }
            var tie = [ColmapDB.Mark(image: cp.photo, x: cp.pixel.x, y: cp.pixel.y)]
            for ob in sc.tracks[best].prefix(4) {
                guard let name = sc.imageNames[ob.image], name != cp.photo, let pts = sc.imagePoints[ob.image], ob.index < pts.count else { continue }
                tie.append(ColmapDB.Mark(image: name, x: pts[ob.index].x, y: pts[ob.index].y, keypoint: ob.index))
            }
            if tie.count >= 2 { ties.append(tie) }
        }
        return (ties, ties.count)
    }

    // MARK: Re-run

    static func newRunFolder(_ p: Project) -> URL {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let base = p.kind == .standalone ? p.runFolder : p.runFolder.deletingLastPathComponent()
        var u = base.appendingPathComponent("align_\(stamp.string(from: Date()))", isDirectory: true)
        var k = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = base.appendingPathComponent("align_\(stamp.string(from: Date()))_\(k)", isDirectory: true)
            k += 1
        }
        return u
    }

    /// Re-runs for projects without a COLMAP model: Object Capture with fewer, relaxed or more photos, or a COLMAP
    /// alignment of the photos from scratch.
    static func runWithoutColmap(_ action: Action, project p: Project, options: RunOptions, ctx: PipelineContext) async throws -> (EngineResult, URL) {
        let fm = FileManager.default
        let outRun = newRunFolder(p)
        try fm.createDirectory(at: outRun, withIntermediateDirectories: true)
        var opts = options
        opts.useMasks = false
        if action == .colmapAlign {
            guard ToolLocator.locate(.colmap) != nil else {
                try? fm.removeItem(at: outRun)
                throw GModelError.unsupported("COLMAP is not installed on this Mac, so the photos cannot be aligned with COLMAP here. Run this on the Mac with COLMAP (your Mac mini), or set COLMAP's location in G-Model › Settings.")
            }
            var r = try await ColmapOpenMVS.run(input: p.input, out: outRun, options: opts, ctx: ctx)
            r.settings["based on"] = p.runFolder.path
            return (r, outRun)
        }
        // Object Capture on a folder of linked photos (hard links: no copies on the same disk).
        let images = outRun.appendingPathComponent("images", isDirectory: true)
        try fm.createDirectory(at: images, withIntermediateDirectories: true)
        var list = p.input.images
        var relaxed = false
        var added: [String] = []
        switch action {
        case .rerun(let excluded):
            list = list.filter { !excluded.contains($0.lastPathComponent) }
        case .relaxed:
            relaxed = true
        case .rebuild:
            break
        case .addPhotos(let urls):
            list += urls
        default:
            throw GModelError.unsupported("\(action.title) needs a COLMAP model. Align the photos with COLMAP first.")
        }
        var used = Set<String>()
        for u in list {
            var name = u.lastPathComponent
            var k = 1
            while used.contains(name) { name = "added\(k)_" + u.lastPathComponent; k += 1 }
            used.insert(name)
            if k > 1 || !p.input.images.contains(u) { added.append(name) }
            let src = u.resolvingSymlinksInPath(), dst = images.appendingPathComponent(name)
            do { try fm.linkItem(at: src, to: dst) } catch { try fm.copyItem(at: src, to: dst) }
        }
        let input = try InputSet.scan(images)
        var r = try await ObjectCapture.run(input: input, out: outRun, options: opts, ctx: ctx, relaxed: relaxed)
        r.engine = "Apple Object Capture (\(action.title.lowercased()))"
        r.settings["based on"] = p.runFolder.path
        if case .rerun(let excluded) = action { r.settings["excluded images"] = excluded.sorted().joined(separator: ", ") }
        if !added.isEmpty { r.settings["added photos"] = added.joined(separator: ", ") }
        return (r, outRun)
    }

    static func run(_ action: Action, project p: Project, options: RunOptions, ctx: PipelineContext) async throws -> (EngineResult, URL) {
        if p.kind != .colmap || action == .colmapAlign { return try await runWithoutColmap(action, project: p, options: options, ctx: ctx) }
        let fm = FileManager.default
        let started = Date()
        let outRun = newRunFolder(p)
        let work = outRun.appendingPathComponent(Engine.colmapOpenMVS.folderName, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let db = work.appendingPathComponent("database.db")
        try? fm.removeItem(at: db)
        try fm.copyItem(at: p.database, to: db)
        var result = EngineResult(engine: "COLMAP + OpenMVS (\(action.title.lowercased()))", folder: work.path, imagesTotal: p.input.images.count)
        result.settings["based on"] = p.runFolder.path
        result.settings["quality"] = options.quality.rawValue
        var imagesFolder = p.input.imagesFolder
        result.settings["image folder"] = imagesFolder.path
        var input = p.input
        let model: URL

        switch action {
        case .rerun(let excluded):
            let keep = p.input.images.map { $0.lastPathComponent }.filter { !excluded.contains($0) }
            let list = work.appendingPathComponent("image_list.txt")
            try keep.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
            result.imagesTotal = keep.count
            result.settings["excluded images"] = excluded.sorted().joined(separator: ", ")
            model = try await ColmapOpenMVS.mapAndFinish(db: db, imagesFolder: imagesFolder, work: work, extra: [], imageList: list,
                                                         ctx: ctx, result: &result)

        case .relaxed:
            try await ColmapOpenMVS.match(db: db, count: p.input.images.count, segments: max(2, p.input.segments), choice: .exhaustive,
                                          ctx: ctx, result: &result, guided: true)
            model = try await ColmapOpenMVS.mapAndFinish(db: db, imagesFolder: imagesFolder, work: work, extra: ColmapOpenMVS.relaxedMapper,
                                                         ctx: ctx, result: &result)

        case .addPhotos(let photos):
            // One folder that holds the original images and the new photos (links, no copies of the originals).
            let combined = work.appendingPathComponent("images", isDirectory: true)
            try fm.createDirectory(at: combined, withIntermediateDirectories: true)
            for u in p.input.images { try? fm.createSymbolicLink(at: combined.appendingPathComponent(u.lastPathComponent), withDestinationURL: u) }
            var added: [String] = []
            let existing = Set(p.input.images.map { $0.lastPathComponent })
            for u in photos {
                var name = u.lastPathComponent
                var k = 1
                while existing.contains(name) || added.contains(name) { name = "added\(k)_" + u.lastPathComponent; k += 1 }
                try fm.copyItem(at: u, to: combined.appendingPathComponent(name))
                added.append(name)
            }
            let list = work.appendingPathComponent("new_images.txt")
            try added.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
            imagesFolder = combined
            input = try InputSet.scan(combined)
            result.imagesTotal = input.images.count
            result.settings["image folder"] = combined.path
            result.settings["added photos"] = added.joined(separator: ", ")
            var opts = options
            opts.useMasks = false
            let before = (try? ColmapDB(db))?.imageCount() ?? 0
            try await ColmapOpenMVS.extractFeatures(input: input, db: db, options: opts, ctx: ctx, result: &result,
                                                    imagesFolder: combined, imageList: list, expected: before + added.count)
            try await ColmapOpenMVS.match(db: db, count: input.images.count, segments: 2, choice: .exhaustive, ctx: ctx, result: &result)
            // Continue the existing reconstruction so the original cameras stay where they are.
            let sparse = work.appendingPathComponent("sparse", isDirectory: true)
            try? fm.removeItem(at: sparse)
            try fm.createDirectory(at: sparse, withIntermediateDirectories: true)
            if let base = p.models.first {
                try await ColmapOpenMVS.step(ctx, "Register new photos (continue model)", try ColmapOpenMVS.tool(.colmap),
                                             ["mapper", "--database_path", db.path, "--image_path", combined.path,
                                              "--input_path", base.path, "--output_path", sparse.path] + ColmapOpenMVS.relaxedMapper,
                                             fraction: 0.3)
            } else {
                try await ColmapOpenMVS.step(ctx, "Sparse reconstruction", try ColmapOpenMVS.tool(.colmap),
                                             ["mapper", "--database_path", db.path, "--image_path", combined.path,
                                              "--output_path", sparse.path] + ColmapOpenMVS.relaxedMapper, fraction: 0.3)
            }
            guard let best = modelFolders(sparse).first else {
                throw GModelError.noModel("COLMAP could not register the new photos. Add manual tie points between a new photo and a registered one.")
            }
            model = try await ColmapOpenMVS.finishSparse(best: best, sparse: sparse, imagesFolder: combined, work: work, ctx: ctx, result: &result)

        case .tiePoints(let ties):
            ctx.step("Insert manual tie points", .running, 0, "")
            let t0 = Date()
            let pairs = try ColmapDB(db).inject(ties: ties)
            ctx.step("Insert manual tie points", .done, Date().timeIntervalSince(t0), "\(ties.count) points, \(pairs) image pairs")
            result.settings["manual tie points"] = "\(ties.count) tie points over \(pairs) image pairs (added to the matches as verified correspondences)"
            model = try await ColmapOpenMVS.mapAndFinish(db: db, imagesFolder: imagesFolder, work: work, extra: ColmapOpenMVS.relaxedMapper,
                                                         ctx: ctx, result: &result)
            let tieFile = work.appendingPathComponent("tie_points.json")
            if let d = try? JSONEncoder().encode(ties) { try? d.write(to: tieFile) }

        case .controlPoints(let ties, let photos):
            guard let base = p.cameraModel else { throw GModelError.noModel("The run has no COLMAP model to extend.") }
            ctx.step("Link control points to the model's tracks", .running, 0, "")
            let t0 = Date()
            let pairs = try ColmapDB(db).inject(ties: ties)
            ctx.step("Link control points to the model's tracks", .done, Date().timeIntervalSince(t0), "\(ties.count) links, \(pairs) image pairs")
            result.settings["control points"] = "\(ties.count) control points for \(photos.joined(separator: ", ")), each linked to the nearest sparse 3D point and its track"
            // Continue the existing model: its cameras stay; the photos register through the control-point links.
            let sparse = work.appendingPathComponent("sparse", isDirectory: true)
            try? fm.removeItem(at: sparse)
            try fm.createDirectory(at: sparse, withIntermediateDirectories: true)
            try await ColmapOpenMVS.step(ctx, "Register photos from control points", try ColmapOpenMVS.tool(.colmap),
                                         ["mapper", "--database_path", db.path, "--image_path", imagesFolder.path,
                                          "--input_path", base.path, "--output_path", sparse.path] + ColmapOpenMVS.relaxedMapper,
                                         fraction: 0.3)
            guard let best = modelFolders(sparse).first else {
                throw GModelError.noModel("COLMAP did not keep a model. Check the control points (residuals in the list) and try again.")
            }
            let got = Set((try? ColmapModelReader.read(best))?.poses.map { $0.name } ?? [])
            let missing = photos.filter { !got.contains($0) }
            if !missing.isEmpty { result.notes.append("Not registered by COLMAP: \(missing.joined(separator: ", ")). Add more or better-spread control points.") }
            if let d = try? JSONEncoder().encode(ties) { try? d.write(to: work.appendingPathComponent("control_point_links.json")) }
            model = try await ColmapOpenMVS.finishSparse(best: best, sparse: sparse, imagesFolder: imagesFolder, work: work, ctx: ctx, result: &result)

        case .refineCalibration:
            guard let base = p.cameraModel else { throw GModelError.noModel("The run has no COLMAP model to refine.") }
            let sparse = work.appendingPathComponent("sparse", isDirectory: true)
            let out = sparse.appendingPathComponent("0", isDirectory: true)
            try? fm.removeItem(at: sparse)
            try fm.createDirectory(at: out, withIntermediateDirectories: true)
            let colmap = try ColmapOpenMVS.tool(.colmap)
            let flags = ["--BundleAdjustment.refine_focal_length", "1", "--BundleAdjustment.refine_principal_point", "1",
                         "--BundleAdjustment.refine_extra_params", "1"]
            if try await ColmapOpenMVS.step(ctx, "Bundle adjustment with calibration", colmap,
                                            ["bundle_adjuster", "--input_path", base.path, "--output_path", out.path] + flags,
                                            fraction: 0.3, optional: true) == nil {
                try await ColmapOpenMVS.step(ctx, "Bundle adjustment (default options)", colmap,
                                             ["bundle_adjuster", "--input_path", base.path, "--output_path", out.path], fraction: 0.3)
                result.notes.append("This COLMAP build did not accept the calibration options; default bundle adjustment was run.")
            } else {
                result.settings["calibration"] = "focal length, principal point and distortion refined in bundle adjustment"
            }
            model = try await ColmapOpenMVS.finishSparse(best: out, sparse: sparse, imagesFolder: imagesFolder, work: work, ctx: ctx, result: &result)

        case .colmapAlign, .rebuild:
            throw GModelError.unsupported("Not available for a COLMAP run.")
        }

        if let before = p.models.first.flatMap(ColmapModel.registeredImages), let after = result.imagesRegistered {
            result.notes.append("Registered images: \(before) before, \(after) after.")
        }
        if options.makeDense {
            try await ColmapOpenMVS.dense(model: model, imagesFolder: imagesFolder, input: input, work: work, options: options,
                                          ctx: ctx, result: &result)
        }
        ctx.progress(1)
        result.seconds = Date().timeIntervalSince(started)
        return (result, outRun)
    }
}
