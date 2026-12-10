import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Open-source engine: COLMAP (sparse) → OpenMVS (dense, mesh, texture), driving the user's own builds.
/// The sparse and dense stages are separate so the Alignment tab can re-run either one on an edited model.
enum ColmapOpenMVS {
    static func tool(_ t: Tool) throws -> URL {
        guard let u = ToolLocator.locate(t) else { throw GModelError.toolMissing(t.rawValue) }
        return u
    }

    /// Runs one tool as a recorded step: timing, status and (for required steps) failure with the last lines of output.
    @discardableResult
    static func step(_ ctx: PipelineContext, _ name: String, _ exe: URL, _ args: [String], cwd: URL? = nil,
                     fraction: Double, optional: Bool = false) async throws -> ProcessRunner.Result? {
        ctx.step(name, .running, 0, "")
        let r = try await ProcessRunner.run(exe, args, cwd: cwd, cancel: ctx.cancel, log: ctx.log)
        if r.status != 0 {
            let tail = r.output.split(separator: "\n").suffix(8).joined(separator: "\n")
            ctx.step(name, optional ? .skipped : .failed, r.seconds, "exit \(r.status)")
            if optional { return nil }
            throw GModelError.stepFailed(name, r.status, tail)
        }
        ctx.step(name, .done, r.seconds, "")
        ctx.progress(fraction)
        return r
    }

    static func run(input: InputSet, out: URL, options: RunOptions, ctx: PipelineContext) async throws -> EngineResult {
        let started = Date()
        let fm = FileManager.default
        let work = out.appendingPathComponent(Engine.colmapOpenMVS.folderName, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var result = EngineResult(engine: Engine.colmapOpenMVS.rawValue, folder: work.path, imagesTotal: input.images.count)
        result.settings["quality"] = options.quality.rawValue
        result.settings["image folder"] = input.imagesFolder.path

        let db = work.appendingPathComponent("database.db")
        var model: URL
        if let rig = input.rig {
            // 360° views: each view direction is its own camera, and the views of a shot form one rig with known
            // relative poses. If the rig reconstruction fails, the views are reconstructed as separate photos.
            do {
                model = try await sparse360(input: input, rig: rig, db: db, work: work, useRig: true, options: options, ctx: ctx, result: &result)
            } catch let e as GModelError {
                if case .cancelled = e { throw e }
                ctx.log("360 rig reconstruction failed (\(e.localizedDescription)); trying again without the rig")
                result.notes.append("The 360° rig reconstruction failed, so the views were reconstructed as separate photos (intrinsics still fixed).")
                model = try await sparse360(input: input, rig: rig, db: db, work: work, useRig: false, options: options, ctx: ctx, result: &result)
            }
        } else {
            if fm.fileExists(atPath: db.path) { try? fm.removeItem(at: db) }
            try await extractFeatures(input: input, db: db, options: options, ctx: ctx, result: &result)
            try await match(db: db, count: input.images.count, segments: input.segments, choice: options.matcher,
                            ctx: ctx, result: &result)
            model = try await mapAndFinish(db: db, imagesFolder: input.imagesFolder, work: work, extra: [],
                                           ctx: ctx, result: &result)
        }
        if options.makeDense {
            try await dense(model: model, imagesFolder: input.imagesFolder, input: input, work: work,
                            options: options, ctx: ctx, result: &result)
        }
        ctx.progress(1)
        result.seconds = Date().timeIntervalSince(started)
        return result
    }

    // MARK: Sparse stage

    /// Sparse reconstruction of 360° views: one PINHOLE camera per view direction (exact, fixed), masks always on,
    /// the views of each shot configured as a COLMAP rig (rig_configurator), rig poses kept fixed.
    static func sparse360(input: InputSet, rig: Panorama360.Rig, db: URL, work: URL, useRig: Bool, options: RunOptions,
                          ctx: PipelineContext, result: inout EngineResult) async throws -> URL {
        let fm = FileManager.default
        let colmap = try tool(.colmap)
        if fm.fileExists(atPath: db.path) { try? fm.removeItem(at: db) }
        let lists = work.appendingPathComponent("view_lists", isDirectory: true)
        try? fm.removeItem(at: lists)
        try fm.createDirectory(at: lists, withIntermediateDirectories: true)
        let f = rig.focal, c = Double(rig.size) / 2
        let name = "Extract features (\(rig.views.count) view directions)"
        ctx.step(name, .running, 0, "")
        var seconds = 0.0
        for v in rig.views {
            if ctx.cancel.isCancelled { throw GModelError.cancelled }
            let names = input.images.map { $0.lastPathComponent }.filter { $0.hasPrefix(v.prefix) }
            guard !names.isEmpty else { continue }
            let list = lists.appendingPathComponent(v.prefix + "list.txt")
            try names.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
            var fe = ["feature_extractor", "--database_path", db.path, "--image_path", input.imagesFolder.path,
                      "--image_list_path", list.path,
                      "--ImageReader.single_camera", "1", "--ImageReader.camera_model", "PINHOLE",
                      "--ImageReader.camera_params", String(format: "%.4f,%.4f,%.4f,%.4f", f, f, c, c)]
            if let m = input.masksFolder { fe += ["--ImageReader.mask_path", m.path] }
            let r = try await ProcessRunner.run(colmap, fe, cwd: nil, cancel: ctx.cancel, log: ctx.log)
            seconds += r.seconds
            if r.status != 0 {
                ctx.step(name, .failed, seconds, "exit \(r.status)")
                throw GModelError.stepFailed(name, r.status, r.output.split(separator: "\n").suffix(8).joined(separator: "\n"))
            }
        }
        ctx.step(name, .done, seconds, "")
        ctx.progress(0.08)
        let inDB = (try? ColmapDB(db))?.imageCount() ?? 0
        result.settings["images in database"] = "\(inDB) of \(input.images.count)"
        result.settings["camera"] = String(format: "PINHOLE, one per view direction (%d), exact and fixed: f = %.1f px, %d × %d px views of %.0f°",
                                           rig.views.count, f, rig.size, rig.size, rig.fov)
        if input.masksFolder != nil { result.settings["masks"] = "360° masks: \(Int(rig.nadirMaskDegrees))° around straight down, and outside each lens" }

        var rigActive = false
        if useRig, let data = Panorama360.colmapRigConfig(rig) {
            let cfg = work.appendingPathComponent("rig_config.json")
            try data.write(to: cfg)
            if try await step(ctx, "Configure 360° rig", colmap, ["rig_configurator", "--database_path", db.path, "--rig_config_path", cfg.path],
                              fraction: 0.10, optional: true) != nil {
                rigActive = true
                result.settings["360 rig"] = "\(rig.views.count) views per shot as one COLMAP rig, relative poses fixed" + (rig.metricBaseline ? " (lens separation from the factory calibration)" : "")
            } else {
                result.notes.append("COLMAP could not configure the 360° rig (needs COLMAP 3.12 or later); the views were treated as separate photos.")
            }
        }
        let frames = rig.shots.count
        try await match(db: db, count: rigActive ? frames : input.images.count, segments: rigActive ? 1 : input.segments,
                        choice: options.matcher, ctx: ctx, result: &result,
                        extra: rigActive ? ["--FeatureMatching.skip_image_pairs_in_same_frame", "1"] : [],
                        exhaustiveLimit: rigActive ? 25 : 400)
        var extra = ["--Mapper.ba_refine_focal_length", "0", "--Mapper.ba_refine_principal_point", "0", "--Mapper.ba_refine_extra_params", "0"]
        if rigActive { extra += ["--Mapper.ba_refine_sensor_from_rig", "0"] }
        return try await mapAndFinish(db: db, imagesFolder: input.imagesFolder, work: work, extra: extra, ctx: ctx, result: &result)
    }

    /// Feature extraction. One shared camera only for sets that really come from one camera at one size
    /// (G-Frames video sets, or photos with identical size and EXIF camera); otherwise one camera per image.
    /// `imageList` restricts extraction to those names (used when adding photos to an existing database).
    static func extractFeatures(input: InputSet, db: URL, options: RunOptions, ctx: PipelineContext,
                                result: inout EngineResult, imagesFolder: URL? = nil, imageList: URL? = nil,
                                expected: Int? = nil) async throws {
        let colmap = try tool(.colmap)
        let folder = imagesFolder ?? input.imagesFolder
        let survey = ImageSurvey.run(input.images)
        var fe = ["feature_extractor", "--database_path", db.path, "--image_path", folder.path]
        if let l = imageList { fe += ["--image_list_path", l.path] }
        if let ph = input.pinhole, imageList == nil {
            fe += ["--ImageReader.single_camera", "1", "--ImageReader.camera_model", "PINHOLE",
                   "--ImageReader.camera_params", String(format: "%.4f,%.4f,%.4f,%.4f", ph.f, ph.f, ph.cx, ph.cy)]
            result.settings["camera"] = "PINHOLE, shared (exact, from G-Frames 360° views)"
        } else if survey.plan(fromGFrames: input.fromGFrames) == .shared && imageList == nil {
            fe += ["--ImageReader.single_camera", "1", "--ImageReader.camera_model", "OPENCV"]
            result.settings["camera"] = "OPENCV, one shared camera (all images \(survey.summary()))"
        } else {
            fe += ["--ImageReader.single_camera", "0", "--ImageReader.camera_model", "SIMPLE_RADIAL"]
            result.settings["camera"] = "SIMPLE_RADIAL, one camera per image (mixed sizes or cameras: \(survey.summary()))"
        }
        if options.useMasks, let m = input.masksFolder {
            fe += ["--ImageReader.mask_path", m.path]
            result.settings["masks"] = "\(input.maskCount) masks (people / overlays excluded from features)"
        }
        try await step(ctx, "Extract features", colmap, fe, fraction: 0.08)

        // Check that COLMAP actually read every image.
        let inDB = (try? ColmapDB(db))?.imageCount() ?? 0
        let want = expected ?? input.images.count
        result.settings["images in database"] = "\(inDB) of \(want)"
        if inDB == 0 { throw GModelError.noModel("COLMAP did not read any of the images. Check the log for the reason.") }
        if inDB < want {
            let note = "COLMAP read \(inDB) of \(want) images; \(want - inDB) were skipped (unreadable or rejected). See the log."
            result.notes.append(note)
            ctx.log("WARNING: \(note)")
        }
    }

    /// `extra` options are tried first and dropped if this COLMAP does not know them. `exhaustiveLimit`: largest
    /// count (images, or 360 shots for rigs) matched exhaustively in Automatic mode.
    static func match(db: URL, count n: Int, segments: Int, choice: MatcherChoice, ctx: PipelineContext,
                      result: inout EngineResult, guided: Bool = false, extra: [String] = [], exhaustiveLimit: Int = 400) async throws {
        let colmap = try tool(.colmap)
        var matcher = choice
        if matcher == .auto {
            matcher = (n <= exhaustiveLimit || (segments > 1 && n <= 1500)) ? .exhaustive : .sequential
        }
        result.settings["matcher"] = matcher.rawValue + (guided ? " + guided" : "")
        var args: [String]
        if matcher == .exhaustive {
            args = ["exhaustive_matcher", "--database_path", db.path]
        } else {
            args = ["sequential_matcher", "--database_path", db.path, "--SequentialMatching.overlap", "15"]
        }
        let name = "Match features (\(matcher.rawValue.lowercased()))"
        if !extra.isEmpty, !guided {
            if try await step(ctx, name, colmap, args + extra, fraction: 0.18, optional: true) != nil { return }
            ctx.log("Matching again without \(extra.joined(separator: " ")) (not supported by this COLMAP)")
        }
        if guided {
            // The option moved from SiftMatching to FeatureMatching in newer COLMAP; try both.
            if try await step(ctx, name, colmap, args + ["--FeatureMatching.guided_matching", "1"], fraction: 0.18, optional: true) == nil {
                try await step(ctx, name + " (older options)", colmap, args + ["--SiftMatching.guided_matching", "1"], fraction: 0.18)
            }
        } else {
            try await step(ctx, name, colmap, args, fraction: 0.18)
        }
    }

    /// Relaxed registration thresholds, used for re-runs and manual tie points (few, but exact, correspondences).
    static let relaxedMapper = ["--Mapper.min_num_matches", "6", "--Mapper.abs_pose_min_num_inliers", "6",
                                "--Mapper.abs_pose_min_inlier_ratio", "0.1", "--Mapper.init_min_num_inliers", "30"]

    /// mapper → largest model → model_analyzer → orientation aligner → sparse PLY. Returns the model folder to densify.
    static func mapAndFinish(db: URL, imagesFolder: URL, work: URL, extra: [String], imageList: URL? = nil,
                             ctx: PipelineContext, result: inout EngineResult) async throws -> URL {
        let fm = FileManager.default
        let colmap = try tool(.colmap)
        let sparse = work.appendingPathComponent("sparse", isDirectory: true)
        try? fm.removeItem(at: sparse)
        try fm.createDirectory(at: sparse, withIntermediateDirectories: true)
        var args = ["mapper", "--database_path", db.path, "--image_path", imagesFolder.path, "--output_path", sparse.path]
        if let l = imageList { args += ["--image_list_path", l.path] }
        args += extra
        if !extra.isEmpty { result.settings["mapper"] = extra.joined(separator: " ") }
        try await step(ctx, "Sparse reconstruction", colmap, args, fraction: 0.30)
        guard let best = ColmapModel.largestModel(in: sparse) else {
            throw GModelError.noModel("COLMAP could not register enough images to build a model. Try more overlap, exhaustive matching, or manual tie points in the Alignment tab.")
        }
        return try await finishSparse(best: best, sparse: sparse, imagesFolder: imagesFolder, work: work, ctx: ctx, result: &result)
    }

    static func finishSparse(best: URL, sparse: URL, imagesFolder: URL, work: URL, ctx: PipelineContext,
                             result: inout EngineResult) async throws -> URL {
        let fm = FileManager.default
        let colmap = try tool(.colmap)
        result.imagesRegistered = ColmapModel.registeredImages(best)
        result.sparsePoints = ColmapModel.pointCount(best)
        result.settings["sparse model"] = best.path
        let models = ColmapModel.modelFolders(in: sparse).count
        if models > 1 {
            result.notes.append("COLMAP produced \(models) separate models; the largest (\(best.lastPathComponent)) was used. Manual tie points in the Alignment tab can join them.")
        }
        if let r = try await step(ctx, "Analyse sparse model", colmap, ["model_analyzer", "--path", best.path], fraction: 0.32, optional: true) {
            let stats = ColmapModel.parseAnalyzer(r.output)
            result.meanReprojectionErrorPx = stats.reprojection
            result.meanTrackLength = stats.trackLength
        }
        var model = best
        let aligned = work.appendingPathComponent("sparse_aligned", isDirectory: true)
        try? fm.removeItem(at: aligned)
        try fm.createDirectory(at: aligned, withIntermediateDirectories: true)
        if try await step(ctx, "Level model (orientation aligner)", colmap,
                          ["model_orientation_aligner", "--image_path", imagesFolder.path,
                           "--input_path", best.path, "--output_path", aligned.path], fraction: 0.35, optional: true) != nil,
           ColmapModel.registeredImages(aligned) != nil {
            model = aligned
            result.settings["orientation"] = "COLMAP model_orientation_aligner"
        } else {
            result.notes.append("Automatic levelling was not available; level the model in the Model tab.")
        }
        let sparsePLY = work.appendingPathComponent("sparse.ply")
        if try await step(ctx, "Export sparse cloud", colmap,
                          ["model_converter", "--input_path", model.path, "--output_path", sparsePLY.path,
                           "--output_type", "PLY"], fraction: 0.37, optional: true) != nil {
            result.sparsePLY = sparsePLY.path
        }
        return model
    }

    // MARK: Dense stage

    static func dense(model: URL, imagesFolder: URL, input: InputSet, work: URL, options: RunOptions,
                      ctx: PipelineContext, result: inout EngineResult) async throws {
        let fm = FileManager.default
        let colmap = try tool(.colmap)
        let useMasks = (options.useMasks || input.rig != nil) && input.masksFolder != nil

        // Undistort for dense matching.
        let dense = work.appendingPathComponent("dense", isDirectory: true)
        try? fm.removeItem(at: dense)
        try await step(ctx, "Undistort images", colmap,
                       ["image_undistorter", "--image_path", imagesFolder.path, "--input_path", model.path,
                        "--output_path", dense.path, "--output_type", "COLMAP",
                        "--max_image_size", "\(options.quality.maxImageSize)"], fraction: 0.42)

        // OpenMVS scene.
        try await step(ctx, "Convert to OpenMVS", try tool(.interfaceCOLMAP),
                       ["-i", ".", "-o", "scene.mvs", "--image-folder", "images"], cwd: dense, fraction: 0.45)

        // Dense cloud. Masked pixels are blacked out in temporary copies so OpenMVS finds no depth there;
        // the original undistorted images are restored before texturing.
        let imgs = dense.appendingPathComponent("images", isDirectory: true)
        let backup = dense.appendingPathComponent("images_unmasked", isDirectory: true)
        var masked = false
        if useMasks && (options.maskDense || input.rig != nil) {
            masked = try MaskApplier.blackOut(undistorted: imgs, backup: backup, input: input, log: ctx.log)
            if masked {
                result.settings["dense masks"] = "masked pixels excluded from depth maps (mask resized to the undistorted image; approximate at strong lens distortion)"
            }
        }
        let densifyArgs = ["scene.mvs", "--resolution-level", "\(options.quality.resolutionLevel)"]
        do {
            try await step(ctx, "Dense point cloud", try tool(.densify), densifyArgs, cwd: dense, fraction: 0.70)
        } catch {
            if masked { try? MaskApplier.restore(undistorted: imgs, backup: backup) }
            throw error
        }
        if masked { try MaskApplier.restore(undistorted: imgs, backup: backup) }
        let densePLY = dense.appendingPathComponent("scene_dense.ply")
        if fm.fileExists(atPath: densePLY.path) {
            result.densePLY = densePLY.path
            result.densePoints = PLY.headerCounts(densePLY)?.vertices
        }
        result.settings["OpenMVS resolution level"] = "\(options.quality.resolutionLevel)"

        guard options.makeMesh else { return }

        // Mesh (newer OpenMVS takes the cloud with -p; older versions read it from the scene).
        let rm = try tool(.reconstructMesh)
        if try await step(ctx, "Mesh", rm, ["scene_dense.mvs", "-p", "scene_dense.ply"], cwd: dense, fraction: 0.80, optional: true) == nil {
            try await step(ctx, "Mesh (legacy options)", rm, ["scene_dense.mvs"], cwd: dense, fraction: 0.80)
        }
        var mesh = newest(in: dense, suffix: "_mesh.ply") ?? dense.appendingPathComponent("scene_dense_mesh.ply")

        if options.refineMesh, let refine = ToolLocator.locate(.refineMesh) {
            if try await step(ctx, "Refine mesh", refine,
                              ["scene_dense.mvs", "-m", mesh.lastPathComponent, "-o", "scene_dense_mesh_refine.mvs",
                               "--resolution-level", "\(options.quality.resolutionLevel + 1)"],
                              cwd: dense, fraction: 0.86, optional: true) != nil,
               let r = newest(in: dense, suffix: "_refine.ply") {
                mesh = r
            }
        }

        // Texture, exported as OBJ.
        let tm = try tool(.textureMesh)
        if try await step(ctx, "Texture mesh", tm,
                          ["scene_dense.mvs", "-m", mesh.lastPathComponent, "-o", "scene_dense_mesh_texture.mvs",
                           "--export-type", "obj", "--resolution-level", "\(options.quality.resolutionLevel)"],
                          cwd: dense, fraction: 0.97, optional: true) == nil {
            let legacyScene = mesh.deletingPathExtension().lastPathComponent + ".mvs"
            try await step(ctx, "Texture mesh (legacy options)", tm, [legacyScene, "--export-type", "obj"], cwd: dense, fraction: 0.97, optional: true)
        }
        if let obj = newest(in: dense, suffix: ".obj") {
            result.meshOBJ = obj.path
            let counts = OBJInfo.counts(obj)
            result.meshVertices = counts.vertices
            result.meshFaces = counts.faces
        } else if let c = PLY.headerCounts(mesh) {
            result.meshVertices = c.vertices
            result.meshFaces = c.faces
            result.notes.append("Texturing did not produce an OBJ; the untextured mesh is \(mesh.lastPathComponent).")
        }
    }

    static func newest(in dir: URL, suffix: String) -> URL? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }
        return names.filter { $0.hasSuffix(suffix) }
            .map { dir.appendingPathComponent($0) }
            .max { a, b in
                let da = (try? fm.attributesOfItem(atPath: a.path)[.modificationDate] as? Date) ?? .distantPast
                let db = (try? fm.attributesOfItem(atPath: b.path)[.modificationDate] as? Date) ?? .distantPast
                return da < db
            }
    }
}

/// Reads COLMAP binary model headers and model_analyzer output.
enum ColmapModel {
    static func modelFolders(in sparse: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: sparse.path)) ?? []
        return names.filter { Int($0) != nil }.map { sparse.appendingPathComponent($0, isDirectory: true) }
    }

    static func largestModel(in sparse: URL) -> URL? {
        modelFolders(in: sparse).max { (registeredImages($0) ?? 0) < (registeredImages($1) ?? 0) }
    }

    private static func firstUInt64(_ url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 8), d.count == 8 else { return nil }
        let v = d.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        return Int(UInt64(littleEndian: v))
    }

    static func registeredImages(_ model: URL) -> Int? { firstUInt64(model.appendingPathComponent("images.bin")) }
    static func pointCount(_ model: URL) -> Int? { firstUInt64(model.appendingPathComponent("points3D.bin")) }

    static func parseAnalyzer(_ text: String) -> (reprojection: Double?, trackLength: Double?) {
        func value(after key: String) -> Double? {
            for line in text.split(separator: "\n") where line.contains(key) {
                let tail = line.components(separatedBy: key).last ?? ""
                let num = tail.split(whereSeparator: { !"0123456789.".contains($0) }).first
                if let n = num, let v = Double(n) { return v }
            }
            return nil
        }
        return (value(after: "Mean reprojection error"), value(after: "Mean track length"))
    }
}

enum OBJInfo {
    static func counts(_ url: URL) -> (vertices: Int, faces: Int) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return (0, 0) }
        defer { try? h.close() }
        var v = 0, f = 0
        var carry = Data()
        while let chunk = try? h.read(upToCount: 8 << 20), !chunk.isEmpty {
            var d = carry
            d.append(chunk)
            var lineStart = d.startIndex
            for i in d.indices where d[i] == 0x0A {
                if i - lineStart >= 2 {
                    let a = d[lineStart], b = d[lineStart + 1]
                    if a == 0x76 && b == 0x20 { v += 1 }       // "v "
                    else if a == 0x66 && b == 0x20 { f += 1 }  // "f "
                }
                lineStart = i + 1
            }
            carry = d[lineStart...]
        }
        return (v, f)
    }
}

/// Blacks out masked pixels in the undistorted image copies used for dense matching.
enum MaskApplier {
    static func blackOut(undistorted: URL, backup: URL, input: InputSet, log: (String) -> Void) throws -> Bool {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: undistorted.path)) ?? []
        try? fm.removeItem(at: backup)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        var done = 0
        for name in names {
            let img = undistorted.appendingPathComponent(name)
            guard let mask = input.masksFolder?.appendingPathComponent(name + ".png"),
                  fm.fileExists(atPath: mask.path) else { continue }
            try fm.copyItem(at: img, to: backup.appendingPathComponent(name))
            if apply(mask: mask, to: img) { done += 1 }
        }
        log("Masked \(done) undistorted images for dense matching.")
        return done > 0
    }

    static func restore(undistorted: URL, backup: URL) throws {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: backup.path)) ?? []
        for name in names {
            let dst = undistorted.appendingPathComponent(name)
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: backup.appendingPathComponent(name), to: dst)
        }
        try? fm.removeItem(at: backup)
    }

    private static func load(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func apply(mask maskURL: URL, to imageURL: URL) -> Bool {
        guard let image = load(imageURL), let mask = load(maskURL) else { return false }
        let w = image.width, h = image.height
        let rgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: rgb,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let mctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return false }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.draw(image, in: rect)
        mctx.interpolationQuality = .high
        mctx.draw(mask, in: rect)
        guard let px = ctx.data?.assumingMemoryBound(to: UInt8.self),
              let mp = mctx.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        let rb = ctx.bytesPerRow, mrb = mctx.bytesPerRow
        for y in 0..<h {
            for x in 0..<w where mp[y * mrb + x] < 128 {
                let o = y * rb + x * 4
                px[o] = 0; px[o + 1] = 0; px[o + 2] = 0
            }
        }
        guard let out = ctx.makeImage() else { return false }
        let type = (imageURL.pathExtension.lowercased() == "png" ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithURL(imageURL as CFURL, type, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }
}
