import Foundation
import AppKit
import simd

/// Methodological reports (PDF + HTML with figures) written after every reconstruction, every alignment
/// re-run and every export, so each model carries a record of how it was made and changed.
@MainActor
enum MethodReport {
    static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return f
    }()

    static func fmt(_ v: Int?) -> String { v.map { $0.formatted() } ?? "—" }
    static func fmt(_ v: Double?, _ f: String = "%.3f") -> String { v.map { String(format: f, $0) } ?? "—" }

    /// What changed in this version of the software (listed in every report).
    static let changes: [String] = [
        "1.4.3: no fixed point-count limits. The cloud sampled from an Object Capture mesh (1 to 100 million points), the largest cloud loaded from a file (up to every point), the points drawn in the 3D views and the points used for plans and sections are settings (G-Model › Settings › Point clouds; the Object Capture cloud also in the Reconstruct tab). E57 and XYZ exports of meshes go up to 50 million points. Large PLY files are written in blocks.",
        "1.4.1–1.4.2: mesh faces that point to missing vertices are dropped on loading; USD and USDZ models are read through Apple's Model I/O.",
        "1.4: 360° photos (equirectangular panoramas or unstitched dual-fisheye photos such as Insta360 .insp) are turned into 16 perspective views per shot with the area under the camera masked; dual-fisheye views use the factory lens calibration in the file, refined so the two lenses agree where they overlap, and take each view from one lens only; with COLMAP the views of each shot are reconstructed as one rig with fixed relative poses and exact intrinsics. Every method report is also written as a Word document (.docx) next to the PDF, with a Word Report button.",
        "1.3: cameras workspace in Alignment (2 or 3 panes: photo list with 3D points per photo, model with the cameras floating around it, view through any camera with a model/photo blend, camera calibration), control points that place photos by PnP and register them in COLMAP, refined calibration; Object Capture camera poses saved; photos placed on any model (PLY, OBJ, E57…); Plans & Sections rebuilt (section lines A–A′ drawn on plans, what lies below or beyond the cut shown faded with adjustable depth, zoom and fit, dimensions, levels and notes in mm, cm or m, key plan, PDF at scale, PNG, DXF and SVG); background colour and mm/cm/m in the Model tab; Alignment opens the latest run by itself and any file inside a run, computes cameras for older Object Capture runs (registration onto the model, or a rebuild), and re-runs Object Capture runs (fewer, relaxed or added photos) or aligns their photos with COLMAP; light/dark appearance chosen in the app.",
        "1.2: E57 point clouds (all scans, with poses), PTS, XYZ, TXT and CSV can be opened; methodological reports (PDF and HTML with figures) after every run, re-run and export; exports in the original file coordinates.",
        "1.1: one camera per image for mixed photo sets (1.0 lost every photo whose size differed from the first); Model tab (views, levelling, rotation, lasso and crop, measurement, georeference, exports for web, Blender, ArchiCAD and AutoCAD); Alignment tab (review, re-run, add photos, manual tie points).",
        "1.0: COLMAP + OpenMVS and Apple Object Capture engines with a comparison report; plans and sections."
    ]

    static let citations: [String] = [
        "Aiblu, A. (2026). G-Model: photogrammetric reconstruction, engine comparison and plan/section drafting for heritage documentation (Version \(AppInfo.version)) [Computer software]. https://github.com/aymenaiblu/G-Model",
        "Aiblu, A. (2026). G-Frames: overlap-driven video frame selection for photogrammetry [Computer software]. Zenodo. https://doi.org/10.5281/zenodo.23674119 (when the images come from G-Frames)",
        "Schönberger, J. L., & Frahm, J.-M. (2016). Structure-from-motion revisited. CVPR. (COLMAP)",
        "Schönberger, J. L., Zheng, E., Pollefeys, M., & Frahm, J.-M. (2016). Pixelwise view selection for unstructured multi-view stereo. ECCV. (COLMAP)",
        "Cernea, D. OpenMVS: Multi-View Stereo Reconstruction Library. https://github.com/cdcseacave/openMVS",
        "Apple Inc. RealityKit Object Capture (PhotogrammetrySession). https://developer.apple.com/documentation/realitykit/photogrammetrysession"
    ]

    // MARK: Figures of a result file

    /// Loads a result (mesh or cloud, thinned for speed) and renders a 3D view and a plan view.
    static func renders(of url: URL) async -> [ViewPreset: CGImage] {
        let loaded: ModelData? = await Task.detached(priority: .utility) { () -> ModelData? in
            if url.pathExtension.lowercased() == "ply", (PLY.headerCounts(url)?.faces ?? 0) == 0,
               let c = try? PLY.read(url, maxPoints: 1_500_000) {
                return ModelData(kind: .cloud, source: url, positions: c.positions, colors: c.colors, sourceCount: c.sourceCount)
            }
            return try? ModelData.load(url)
        }.value
        guard let m = loaded else { return [:] }
        let c = ModelSceneController()
        c.pointSize = 2
        c.setModel(m, flipV: UserDefaults.standard.object(forKey: "flipTextureV") as? Bool ?? true, shaded: false)
        c.updateVisibility(vertexAlive: [Bool](repeating: true, count: m.vertexCount), faceAlive: [Bool](repeating: true, count: m.faceCount))
        let (p, _) = WorkspaceState.initialPlacement(url)
        c.setPlacement(p)
        let step = max(1, m.vertexCount / 100_000)
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        var i = 0
        while i < m.vertexCount { let w = p.apply(SIMD3<Double>(m.positions[i])); lo = simd_min(lo, w); hi = simd_max(hi, w); i += step }
        return c.render([.iso, .top], center: (lo + hi) / 2, radius: simd_length(hi - lo) / 2)
    }

    // MARK: Reconstruction and alignment runs

    /// Writes report.pdf, report.docx and report.html into a run folder. `previous` is the run an alignment re-run was based on.
    @discardableResult
    static func writeRunReport(_ r: RunReport, folder: URL, input: InputSet?, previous: RunReport? = nil,
                               action: String? = nil) async -> URL? {
        var doc = ReportDocument(title: action == nil ? "Reconstruction report" : "Alignment re-run report")
        let setName = URL(fileURLWithPath: r.inputFolder).lastPathComponent
        doc.add(.title(action == nil ? "Photogrammetric reconstruction: method and results" : "Image alignment re-run: method and results",
                       "\(setName) · \(folder.lastPathComponent) · \(dateFormat.string(from: Date())) · \(AppInfo.name) · \(AppInfo.credit)"))

        // 1. Summary
        doc.add(.heading("1. Summary"))
        let engines = r.engines.map { $0.engine }.joined(separator: " and ")
        var summary = "\(r.images) images from “\(setName)” were processed with \(engines.isEmpty ? "no engine (the run failed)" : engines) at \(r.quality) quality."
        if let action { summary += " This run re-used an earlier reconstruction: \(action)." }
        for e in r.engines {
            summary += " \(e.engine) registered \(e.imagesRegistered.map { "\($0)" } ?? "an unknown number") of \(e.imagesTotal) images"
            if let d = e.densePoints { summary += " and produced \(d.formatted()) dense points" }
            if let f = e.meshFaces { summary += (e.densePoints == nil ? " and produced" : " and") + " a mesh of \(f.formatted()) faces" }
            summary += " in \(RunReport.duration(e.seconds))."
        }
        doc.add(.paragraph(summary))
        if !r.engines.isEmpty {
            var rows = [["Measure"] + r.engines.map { $0.engine }]
            let measures: [(String, (EngineResult) -> String)] = [
                ("Registered images", { e in e.imagesRegistered.map { "\($0) / \(e.imagesTotal)" } ?? "—" }),
                ("Sparse points", { fmt($0.sparsePoints) }),
                ("Mean reprojection error (px)", { fmt($0.meanReprojectionErrorPx) }),
                ("Mean track length", { fmt($0.meanTrackLength, "%.2f") }),
                ("Dense points", { fmt($0.densePoints) }),
                ("Mesh vertices", { fmt($0.meshVertices) }),
                ("Mesh faces", { fmt($0.meshFaces) }),
                ("Processing time", { RunReport.duration($0.seconds) })]
            for (n, f) in measures { rows.append([n] + r.engines.map(f)) }
            doc.add(.table(rows, widths: [CGFloat(1.4)] + r.engines.map { _ in CGFloat(1) }))
        }

        // 2. Input data
        doc.add(.heading("2. Input data"))
        var inRows = [["Item", "Value"], ["Image folder", r.inputFolder], ["Images", "\(r.images)"],
                      ["Masks", r.masks > 0 ? "\(r.masks) (people and burned-in overlays excluded)" : "none"],
                      ["Source", r.fromGFrames ? "G-Frames set\(r.sourceVideo.map { " from \($0)" } ?? "")" : "photo folder"]]
        if let input {
            let survey = ImageSurvey.run(input.images)
            inRows.append(["Image sizes and cameras", survey.summary()])
            inRows.append(["Distinct sizes", "\(survey.distinctSizes)"])
        }
        doc.add(.table(inRows, widths: [1, 3]))
        if let input, let sheet = ReportDocument.contactSheet(input.images) {
            doc.add(.figure(sheet, "Figure 1. A sample of the input images (\(min(12, input.images.count)) of \(input.images.count), evenly spaced through the set)."))
        }

        // 3. Method
        doc.add(.heading("3. Method"))
        var figNo = 2
        for e in r.engines {
            doc.add(.subheading(e.engine))
            if e.engine.hasPrefix(Engine.colmapOpenMVS.rawValue) {
                doc.add(.paragraph("Structure from motion with COLMAP, then multi-view stereo, meshing and texturing with OpenMVS, using the researcher's own builds of both. "
                    + "Features were extracted with \(e.settings["camera"] ?? "COLMAP's default camera model")\(e.settings["masks"] != nil ? ", ignoring masked pixels" : ""). "
                    + "Images were matched with the \(e.settings["matcher"] ?? r.matcher) strategy and registered incrementally by COLMAP's mapper\(e.settings["mapper"] != nil ? " with relaxed thresholds (\(e.settings["mapper"]!))" : ""); the largest model was kept. "
                    + "The sparse model was levelled with COLMAP's orientation aligner where possible, undistorted, and densified by OpenMVS DensifyPointCloud at resolution level \(e.settings["OpenMVS resolution level"] ?? "—")\(e.settings["dense masks"] != nil ? " with masked pixels blacked out" : ""). "
                    + "ReconstructMesh built the surface and TextureMesh projected the photographs onto it."))
            } else if e.engine.hasPrefix(Engine.objectCapture.rawValue) {
                doc.add(.paragraph("Apple Object Capture (RealityKit PhotogrammetrySession) on the Mac's GPU, at \(e.settings["detail"] ?? "the chosen") detail, with \(e.settings["sample ordering"] ?? "sequential") sample ordering, \(e.settings["feature sensitivity"] ?? "normal") feature sensitivity and object masking \(e.settings["object masking"] ?? "off"). "
                    + "Object Capture is closed source: its internal steps and parameters are not exposed. Its coloured point cloud is sampled from the textured mesh, not a native dense cloud."))
            }
            let settings = e.settings.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
            if !settings.isEmpty { doc.add(.table([["Setting", "Value"]] + settings, widths: [1, 3])) }
            let steps = r.steps.filter { $0.engine == e.engine || (r.engines.count == 1) }
            if !steps.isEmpty {
                doc.add(.table([["Step", "Status", "Time", "Note"]] + steps.map { [$0.name, $0.status.rawValue, $0.seconds > 0 ? RunReport.duration($0.seconds) : "", $0.note] },
                               widths: [2.2, 0.8, 0.8, 2]))
            }
        }

        // 4. Results
        doc.add(.heading("4. Results"))
        for e in r.engines {
            var files: [[String]] = [["Output", "File"]]
            if let p = e.sparsePLY { files.append(["Sparse cloud", p]) }
            if let p = e.densePLY { files.append(["Dense / sampled cloud", p]) }
            if let p = e.meshOBJ { files.append(["Textured mesh (OBJ)", p]) }
            if let p = e.meshUSDZ { files.append(["Textured mesh (USDZ)", p]) }
            doc.add(.subheading(e.engine))
            if files.count > 1 { doc.add(.table(files, widths: [1, 3])) }
            if let path = e.meshOBJ ?? e.densePLY ?? e.sparsePLY {
                let imgs = await renders(of: URL(fileURLWithPath: path))
                let what = e.meshOBJ != nil ? "textured mesh" : (e.densePLY != nil ? "dense cloud" : "sparse cloud")
                if let a = imgs[.iso] { doc.add(.figure(a, "Figure \(figNo). \(e.engine): \(what), 3D view (orientation as produced; not yet levelled or scaled).")); figNo += 1 }
                if let b = imgs[.top] { doc.add(.figure(b, "Figure \(figNo). \(e.engine): \(what), top view (orthographic).")); figNo += 1 }
            }
            for n in e.notes { doc.add(.note(n)) }
        }
        if !r.errors.isEmpty {
            doc.add(.subheading("Errors"))
            doc.add(.bullets(r.errors))
        }

        // 5. Updates and enhancements
        doc.add(.heading("5. Updates and enhancements"))
        if let prev = previous {
            doc.add(.paragraph("This run is an alignment re-run based on the run of \(prev.created) (\(action ?? "re-run")). Changes against that run:"))
            var rows = [["Measure", "Before", "After"]]
            let before = prev.engines.first { $0.engine.hasPrefix(Engine.colmapOpenMVS.rawValue) } ?? prev.engines.first
            if let a = r.engines.first {
                rows.append(["Registered images", before.flatMap { b in b.imagesRegistered.map { "\($0) / \(b.imagesTotal)" } } ?? "—",
                             a.imagesRegistered.map { "\($0) / \(a.imagesTotal)" } ?? "—"])
                rows.append(["Sparse points", fmt(before?.sparsePoints), fmt(a.sparsePoints)])
                rows.append(["Mean reprojection error (px)", fmt(before?.meanReprojectionErrorPx), fmt(a.meanReprojectionErrorPx)])
                rows.append(["Dense points", fmt(before?.densePoints), fmt(a.densePoints)])
                rows.append(["Mesh faces", fmt(before?.meshFaces), fmt(a.meshFaces)])
            }
            doc.add(.table(rows, widths: [1.6, 1, 1]))
        } else {
            doc.add(.paragraph("First reconstruction of this image set; no earlier run was changed. Later re-runs (Alignment tab) and model edits and exports (Model tab) write their own reports that record each change."))
        }
        doc.add(.subheading("Software version"))
        doc.add(.bullets(changes))

        // 6. Software, scale, citation
        doc.add(.heading("6. Software, scale and citation"))
        doc.add(.table([["Tool", "Location"]] + r.tools.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }, widths: [1, 3]))
        doc.add(.paragraph("Scale: photogrammetry from images alone has no metric scale. Measurements become metric after setting a known length or fitting ground control points in the Model tab."))
        doc.add(.subheading("Cite"))
        doc.add(.bullets(citations))
        return try? doc.write(folder: folder, base: "report")
    }

    // MARK: Model edits and export

    /// Looks for the reconstruction report of the run a model file belongs to.
    static func sourceRun(of url: URL) -> (RunReport, URL)? {
        var d = url.deletingLastPathComponent()
        for _ in 0..<5 {
            let f = d.appendingPathComponent("report.json")
            if let data = try? Data(contentsOf: f), let r = try? JSONDecoder().decode(RunReport.self, from: data) { return (r, d) }
            d = d.deletingLastPathComponent()
        }
        return nil
    }

    static func writeExportReport(_ ws: WorkspaceState, folder: URL, files: [String], coordinates: CoordinateChoice) -> URL? {
        guard let m = ws.model else { return nil }
        var doc = ReportDocument(title: "\(ws.name) — model report")
        doc.add(.title("\(ws.name): processing, measurement and export",
                       "\(m.source.lastPathComponent) · \(dateFormat.string(from: Date())) · \(AppInfo.name) · \(AppInfo.credit)"))

        // 1. Source
        doc.add(.heading("1. Source model"))
        var rows = [["Item", "Value"], ["File", m.source.path],
                    ["Type", m.kind == .mesh ? "Mesh, \(m.faceCount.formatted()) faces, \(m.vertexCount.formatted()) vertices\(m.hasTexture ? ", textured" : "")" : "Point cloud, \(m.vertexCount.formatted()) points loaded of \(m.sourceCount.formatted())"]]
        if let src = sourceRun(of: m.source) {
            let run = src.0, dir = src.1
            rows.append(["Produced by", "\(run.engines.map { $0.engine }.joined(separator: " and ")), \(run.created)"])
            rows.append(["Input", "\(run.images) images from \(run.inputFolder)"])
            if let e = run.engines.first(where: { m.source.path.hasPrefix($0.folder) }) ?? run.engines.first {
                rows.append(["Registered images", e.imagesRegistered.map { "\($0) / \(e.imagesTotal)" } ?? "—"])
            }
            rows.append(["Reconstruction report", dir.appendingPathComponent(FileManager.default.fileExists(atPath: dir.appendingPathComponent("report.pdf").path) ? "report.pdf" : "report.txt").path])
        }
        doc.add(.table(rows, widths: [1, 3]))
        for n in m.notes { doc.add(.note(n)) }

        // 2. Updates and enhancements
        doc.add(.heading("2. Updates and enhancements"))
        doc.add(.paragraph("Every change made to the model in G-Model, in order. The original file was not modified; orientation, scale and deletions are applied on export."))
        doc.add(.bullets(ws.history.isEmpty ? ["No changes."] : ws.history))
        let p = ws.placement, R = p.R
        doc.add(.subheading("Resulting transform (file coordinates → model coordinates)"))
        doc.add(.paragraph("model = s · R · (file − c) + t, with c the centre of the file's bounding box."))
        doc.add(.table([["Term", "Value"],
                        ["Scale s", String(format: "%.6f", p.s)],
                        ["Rotation R (rows)", (0..<3).map { r in String(format: "%.5f  %.5f  %.5f", R[0][r], R[1][r], R[2][r]) }.joined(separator: "  |  ")],
                        ["Translation t", String(format: "%.4f, %.4f, %.4f", p.t[0], p.t[1], p.t[2])],
                        ["Centre c (file units)", String(format: "%.4f, %.4f, %.4f", m.origin.x, m.origin.y, m.origin.z)],
                        ["Units", ws.metres ? "metres" : "model units (not scaled)"],
                        ["Deleted", ws.deletedCount == 0 ? "nothing" : "\(ws.deletedCount.formatted()) \(m.kind == .mesh ? "vertices (and their faces)" : "points")"]],
                       widths: [1, 3]))

        // 3. Figures
        doc.add(.heading("3. Views"))
        let imgs = ws.scene.render([.iso, .top, .front], center: ws.viewCenter, radius: ws.worldExtent)
        var fig = 1
        let views: [(ViewPreset, String)] = [(.iso, "3D view"), (.top, "top view (orthographic, plan)"), (.front, "front view (orthographic, elevation)")]
        for (pr, label) in views {
            if let im = imgs[pr] { doc.add(.figure(im, "Figure \(fig). \(ws.name), \(label), with measurements.")); fig += 1 }
        }

        // 4. Model dimensions and measurements
        doc.add(.heading("4. Dimensions and measurements"))
        if let s = ws.stats {
            var r = [["Quantity", "Value"],
                     ["Size X × Y", String(format: "%.3f × %.3f %@", s.size.x, s.size.y, ws.unit)],
                     ["Height (Z)", String(format: "%.3f %@ (%.3f to %.3f)", s.size.z, ws.unit, s.minZ, s.maxZ)]]
            if let a = s.surfaceArea { r.append(["Surface area", String(format: "%.2f %@²", a, ws.unit)]) }
            doc.add(.table(r, widths: [1, 2]))
        }
        if ws.measurements.isEmpty {
            doc.add(.paragraph("No measurements were taken."))
        } else {
            var r = [["Name", "Type", "Value", "Details"]]
            for ms in ws.measurements {
                let lines = ws.lines(for: ms)
                r.append([ms.name, ms.kind.rawValue, ws.shortLabel(ms), lines.dropFirst().map { "\($0.0): \($0.1)" }.joined(separator: "; ")])
            }
            doc.add(.table(r, widths: [1, 0.7, 1, 3]))
        }

        // 5. Georeference
        doc.add(.heading("5. Georeference"))
        if let g = ws.geo {
            let u = Geo.utm(lat: g.origin.lat, lon: g.origin.lon)
            var r = [["Item", "Value"], ["Method", g.method.rawValue],
                     ["Origin (WGS84)", String(format: "%.8f°, %.8f°, %.3f m (ellipsoidal)", g.origin.lat, g.origin.lon, g.origin.h)],
                     ["Origin (UTM \(u.label))", String(format: "E %.3f  N %.3f", u.easting, u.northing)],
                     ["Heading of model +Y", String(format: "%.3f° clockwise from north", g.headingDegrees)],
                     ["Scale to metres", String(format: "%.6f", g.worldToENU.s)]]
            if let rms = g.rms { r.append(["Control-point RMS", String(format: "%.3f m", rms)]) }
            doc.add(.table(r, widths: [1, 2.5]))
            if !g.controlPoints.isEmpty {
                var c = [["Point", "Used", "Latitude", "Longitude", "Height", "Residual"]]
                for cp in g.controlPoints {
                    c.append([cp.name, cp.use ? "yes" : "no", fmt(cp.lat, "%.8f"), fmt(cp.lon, "%.8f"), fmt(cp.h, "%.3f"),
                              cp.residual.map { String(format: "%.3f m", $0) } ?? "—"])
                }
                doc.add(.table(c, widths: [0.8, 0.5, 1.2, 1.2, 0.8, 0.8]))
                doc.add(.note(g.keepLevel ? "Fit: 4-parameter plan fit with a height offset (model kept level)." : "Fit: 7-parameter similarity (Horn's closed-form quaternion method)."))
            }
        } else {
            doc.add(.paragraph("The model is not georeferenced."))
        }

        // 6. Exported files
        doc.add(.heading("6. Exported files"))
        doc.add(.paragraph("Folder: \(folder.path). Coordinates for PLY, E57, XYZ and DXF: \(coordinates.rawValue). Z is up in PLY, STL, E57, XYZ and DXF; Y is up in GLB, OBJ and USDZ (their standard)."))
        doc.add(.bullets(files))

        // 7. Version and citation
        doc.add(.heading("7. Software and citation"))
        doc.add(.bullets(changes))
        doc.add(.subheading("Cite"))
        doc.add(.bullets(citations))
        return try? doc.write(folder: folder, base: "\(ws.name)_report")
    }
}
