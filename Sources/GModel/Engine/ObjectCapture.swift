import Foundation
import simd
import RealityKit
import CoreVideo
import CoreGraphics
import ImageIO

/// Apple's photogrammetry engine (RealityKit PhotogrammetrySession), running on the Mac's GPU.
/// Closed source: G-Model records its settings and outputs, but its internal steps are not observable.
enum ObjectCapture {
    static var isSupported: Bool { PhotogrammetrySession.isSupported }

    static func detail(_ q: Quality) -> PhotogrammetrySession.Request.Detail {
        switch q {
        case .preview: return .reduced
        case .standard: return .medium
        case .high: return .full
        }
    }

    /// `relaxed`: photos treated as unordered and the most sensitive feature detection (for photos that did not align).
    static func run(input: InputSet, out: URL, options: RunOptions, ctx: PipelineContext, relaxed: Bool = false) async throws -> EngineResult {
        guard isSupported else { throw GModelError.unsupported("Apple Object Capture is not supported on this Mac.") }
        let started = Date()
        let fm = FileManager.default
        let work = out.appendingPathComponent(Engine.objectCapture.folderName, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var result = EngineResult(engine: Engine.objectCapture.rawValue, folder: work.path, imagesTotal: input.images.count)

        var config = PhotogrammetrySession.Configuration()
        config.sampleOrdering = (relaxed || input.rig != nil) ? .unordered : .sequential   // video frames are in order; 360 views are not
        config.featureSensitivity = (relaxed || options.quality == .high) ? .high : .normal
        config.isObjectMaskingEnabled = false        // keep the whole scene, not an isolated object
        result.settings["detail"] = "\(detail(options.quality))"
        result.settings["sample ordering"] = relaxed ? "unordered" : "sequential"
        result.settings["feature sensitivity"] = (relaxed || options.quality == .high) ? "high" : "normal"
        result.settings["image folder"] = input.imagesFolder.path
        result.settings["object masking"] = "off (whole scene)"

        let useMasks = options.useMasks && input.masksFolder != nil
        let session: PhotogrammetrySession
        if useMasks {
            // Per-image masks: white = use. Supplied to Object Capture as each sample's object mask.
            let samples = SampleSequence(input: input)
            session = try PhotogrammetrySession(input: samples, configuration: config)
            result.settings["masks"] = "\(input.maskCount) masks supplied as sample masks"
        } else {
            session = try PhotogrammetrySession(input: input.imagesFolder, configuration: config)
        }

        let usdz = work.appendingPathComponent("model.usdz")
        let objDir = work.appendingPathComponent("model_obj", isDirectory: true)
        try? fm.removeItem(at: usdz)
        try? fm.removeItem(at: objDir)
        try fm.createDirectory(at: objDir, withIntermediateDirectories: true)
        // Object Capture's own .pointCloud output is sparse, so the coloured cloud is sampled from the
        // textured OBJ surface afterwards (labelled as such in the report). The OBJ is always requested.
        var requests: [PhotogrammetrySession.Request] = [.modelFile(url: objDir, detail: detail(options.quality))]
        if options.makeMesh { requests.append(.modelFile(url: usdz, detail: detail(options.quality))) }
        requests.append(.poses)        // camera positions, for the Alignment tab's camera views

        ctx.step("Object Capture", .running, 0, "")
        try session.process(requests: requests)
        let cancelWatch = Task.detached {
            while !Task.isCancelled {
                if ctx.cancel.isCancelled { session.cancel(); break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        defer { cancelWatch.cancel() }

        var invalid = 0, skipped = 0
        var errors: [String] = []
        outer: for try await output in session.outputs {
            switch output {
            case .requestProgress(_, let fraction):
                ctx.progress(fraction)
            case .requestComplete(_, let res):
                switch res {
                case .modelFile(let url):
                    if url.pathExtension.lowercased() == "usdz" {
                        result.meshUSDZ = url.path
                    } else if let obj = ColmapOpenMVS.newest(in: url, suffix: ".obj") {
                        result.meshOBJ = obj.path
                        let c = OBJInfo.counts(obj)
                        result.meshVertices = c.vertices
                        result.meshFaces = c.faces
                    }
                    ctx.log("Object Capture model written: \(url.lastPathComponent)")
                case .poses(let poses):
                    let n = savePoses(poses, input: input, to: work.appendingPathComponent("poses.json"))
                    result.settings["camera poses"] = "\(n) camera poses saved (poses.json)"
                    ctx.log("Object Capture camera poses saved: \(n)")
                default:
                    break
                }
            case .requestError(_, let error):
                errors.append(error.localizedDescription)
                ctx.log("Object Capture request error: \(error.localizedDescription)")
            case .invalidSample(let id, let reason):
                invalid += 1
                ctx.log("Invalid sample \(id): \(reason)")
            case .skippedSample(let id):
                skipped += 1
                ctx.log("Skipped sample \(id)")
            case .processingCancelled:
                ctx.step("Object Capture", .failed, Date().timeIntervalSince(started), "cancelled")
                throw GModelError.cancelled
            case .processingComplete:
                break outer
            default:
                break
            }
        }
        let secs = Date().timeIntervalSince(started)
        if options.makeDense, let objPath = result.meshOBJ {
            ctx.step("Sample coloured cloud from mesh", .running, 0, "")
            let t0 = Date()
            do {
                let target = PointBudget.sampledCloud(for: options.quality)
                let cloud = try MeshSampler.sample(objURL: URL(fileURLWithPath: objPath), count: target)
                let url = work.appendingPathComponent("point_cloud_sampled.ply")
                try PLY.write(cloud, to: url)
                result.densePLY = url.path
                result.densePoints = cloud.count
                result.settings["point cloud"] = "\(cloud.count) points sampled uniformly by area from the textured mesh, coloured from its texture (not a native dense cloud; " + (PointBudget.sampledSetting > 0 ? "count set in Settings" : "count by quality preset") + ")"
                ctx.step("Sample coloured cloud from mesh", .done, Date().timeIntervalSince(t0), "")
            } catch {
                ctx.step("Sample coloured cloud from mesh", .failed, Date().timeIntervalSince(t0), error.localizedDescription)
                result.notes.append("Point cloud sampling failed: \(error.localizedDescription)")
            }
        }
        if !options.makeMesh, let obj = result.meshOBJ {
            result.notes.append("Mesh kept at \(obj) (needed for the point cloud).")
        }
        if result.densePLY == nil && result.meshOBJ == nil && result.meshUSDZ == nil {
            ctx.step("Object Capture", .failed, secs, errors.first ?? "no output")
            throw GModelError.noModel("Object Capture produced no model. " + (errors.first ?? ""))
        }
        ctx.step("Object Capture", .done, secs, "")
        if invalid > 0 || skipped > 0 {
            result.notes.append("Object Capture rejected \(invalid) and skipped \(skipped) of \(input.images.count) images.")
        }
        result.imagesRegistered = input.images.count - invalid - skipped
        result.notes.append("Registered-image count is inferred from rejected/skipped samples; Object Capture does not report camera registration directly.")
        result.notes += errors.map { "Request error: \($0)" }
        result.seconds = secs
        ctx.progress(1)
        return result
    }

    /// Camera poses with their image names (rotation as a quaternion, camera position), in the session's frame.
    static func poseEntries(_ poses: PhotogrammetrySession.Poses, input: InputSet) -> [ObjectCapturePoses.Entry] {
        var entries: [ObjectCapturePoses.Entry] = []
        for (id, pose) in poses.posesBySample {
            let name = poses.urlsBySample[id]?.lastPathComponent ?? (id >= 0 && id < input.images.count ? input.images[id].lastPathComponent : "\(id)")
            let q = pose.rotation, t = pose.translation
            entries.append(.init(name: name, rotation: [q.imag.x, q.imag.y, q.imag.z, q.real], translation: [t.x, t.y, t.z]))
        }
        return entries.sorted { $0.name < $1.name }
    }

    static func savePoses(_ poses: PhotogrammetrySession.Poses, input: InputSet, to url: URL) -> Int {
        write(poseEntries(poses, input: input), note: nil, to: url)
    }

    @discardableResult
    static func write(_ entries: [ObjectCapturePoses.Entry], note: String?, to url: URL) -> Int {
        var file = ObjectCapturePoses(poses: entries)
        if let note { file.note = note }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(file) { try? d.write(to: url) }
        return entries.count
    }

    /// Cameras for an Object Capture run made before G-Model saved them: a new session estimates the camera poses and
    /// its sparse point cloud; the point cloud is registered onto the run's model (scale, rotation, translation), and
    /// the cameras are moved by the same transform, so they sit on the existing model. Writes poses.json in `work`.
    /// Returns false (and writes nothing) when the new session's cloud does not fit the model well enough.
    static func computeCameras(input: InputSet, model: URL, work: URL, ctx: PipelineContext) async throws -> (note: String, registered: Bool) {
        guard isSupported else { throw GModelError.unsupported("Apple Object Capture is not supported on this Mac.") }
        let started = Date()
        var config = PhotogrammetrySession.Configuration()
        config.sampleOrdering = .sequential
        config.featureSensitivity = .normal
        config.isObjectMaskingEnabled = false
        ctx.step("Estimate cameras (Object Capture)", .running, 0, "")
        let session = try PhotogrammetrySession(input: input.imagesFolder, configuration: config)
        try session.process(requests: [.poses, .pointCloud])
        let cancelWatch = Task.detached {
            while !Task.isCancelled {
                if ctx.cancel.isCancelled { session.cancel(); break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        defer { cancelWatch.cancel() }
        var entries: [ObjectCapturePoses.Entry] = []
        var cloud: [SIMD3<Double>] = []
        var errors: [String] = []
        outer: for try await output in session.outputs {
            switch output {
            case .requestProgress(_, let fraction):
                ctx.progress(fraction * 0.9)
            case .requestComplete(_, let res):
                switch res {
                case .poses(let poses):
                    entries = poseEntries(poses, input: input)
                    ctx.log("Object Capture estimated \(entries.count) camera poses")
                case .pointCloud(let pc):
                    cloud = pc.points.map { SIMD3<Double>($0.position) }
                    ctx.log("Object Capture point cloud: \(cloud.count) points")
                default:
                    break
                }
            case .requestError(_, let error):
                errors.append(error.localizedDescription)
                ctx.log("Object Capture request error: \(error.localizedDescription)")
            case .processingCancelled:
                ctx.step("Estimate cameras (Object Capture)", .failed, Date().timeIntervalSince(started), "cancelled")
                throw GModelError.cancelled
            case .processingComplete:
                break outer
            default:
                break
            }
        }
        guard !entries.isEmpty else {
            ctx.step("Estimate cameras (Object Capture)", .failed, Date().timeIntervalSince(started), errors.first ?? "no poses")
            throw GModelError.noModel("Object Capture returned no camera poses. " + (errors.first ?? ""))
        }
        ctx.step("Estimate cameras (Object Capture)", .done, Date().timeIntervalSince(started), "\(entries.count) cameras")

        // Bring the new session's frame onto the existing model.
        ctx.step("Register cameras to the model", .running, 0, "")
        let t0 = Date()
        let target: [SIMD3<Double>]
        if model.pathExtension.lowercased() == "obj" {
            target = try MeshSampler.sample(objURL: model, count: 120_000).positions.map { SIMD3<Double>($0) }
        } else {
            target = try PLY.read(model, maxPoints: 120_000).positions.map { SIMD3<Double>($0) }
        }
        guard let r = CloudRegistration.register(source: cloud, target: target, cancel: { ctx.cancel.isCancelled }) else {
            if ctx.cancel.isCancelled { throw GModelError.cancelled }
            ctx.step("Register cameras to the model", .failed, Date().timeIntervalSince(t0), "point cloud too small")
            return ("Object Capture's point cloud was too small to place the cameras on the existing model.", false)
        }
        guard r.accepted else {
            ctx.step("Register cameras to the model", .failed, Date().timeIntervalSince(t0), String(format: "fit %.1f%%", r.relativeError * 100))
            return (String(format: "The new session's points did not fit the existing model closely enough (%.1f%% of its size).", r.relativeError * 100), false)
        }
        let T = r.transform
        let note = String(format: "Cameras from a new Object Capture session, registered onto %@ by point-cloud ICP (scale %.4f, trimmed mean distance %.2f%% of the model size).",
                          model.lastPathComponent, T.s, r.relativeError * 100)
        let R = T.R
        let moved = entries.map { e -> ObjectCapturePoses.Entry in
            let q = simd_quatd(ix: Double(e.rotation[0]), iy: Double(e.rotation[1]), iz: Double(e.rotation[2]), r: Double(e.rotation[3]))
            let rot = R * simd_double3x3(q)
            let q2 = simd_quatd(rot)
            let c = T.apply(SIMD3(Double(e.translation[0]), Double(e.translation[1]), Double(e.translation[2])))
            return .init(name: e.name, rotation: [Float(q2.imag.x), Float(q2.imag.y), Float(q2.imag.z), Float(q2.real)],
                         translation: [Float(c.x), Float(c.y), Float(c.z)])
        }
        write(moved, note: note, to: work.appendingPathComponent("poses.json"))
        ctx.step("Register cameras to the model", .done, Date().timeIntervalSince(t0), String(format: "fit %.2f%%", r.relativeError * 100))
        ctx.progress(1)
        return (note, true)
    }
}

/// Lazily loads images (and masks) as PhotogrammetrySamples so memory stays flat for large sets.
struct SampleSequence: Sequence {
    let input: InputSet

    func makeIterator() -> Iterator { Iterator(input: input) }

    struct Iterator: IteratorProtocol {
        let input: InputSet
        var index = 0

        mutating func next() -> PhotogrammetrySample? {
            while index < input.images.count {
                let i = index
                index += 1
                let url = input.images[i]
                guard let img = Self.load(url), let pb = Self.pixelBuffer(img, gray: false) else { continue }
                var s = PhotogrammetrySample(id: i, image: pb)
                if let m = input.maskURL(for: url), let mi = Self.load(m),
                   let mpb = Self.pixelBuffer(mi, gray: true, width: img.width, height: img.height) {
                    s.objectMask = mpb
                }
                return s
            }
            return nil
        }

        static func load(_ url: URL) -> CGImage? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        }

        static func pixelBuffer(_ img: CGImage, gray: Bool, width: Int? = nil, height: Int? = nil) -> CVPixelBuffer? {
            let w = width ?? img.width, h = height ?? img.height
            var pb: CVPixelBuffer?
            let fmt = gray ? kCVPixelFormatType_OneComponent8 : kCVPixelFormatType_32BGRA
            let attrs: [CFString: Any] = [kCVPixelBufferCGImageCompatibilityKey: true,
                                          kCVPixelBufferCGBitmapContextCompatibilityKey: true]
            guard CVPixelBufferCreate(nil, w, h, fmt, attrs as CFDictionary, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
            CVPixelBufferLockBaseAddress(buf, [])
            defer { CVPixelBufferUnlockBaseAddress(buf, []) }
            let space = gray ? CGColorSpaceCreateDeviceGray() : (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB())
            let info = gray ? CGImageAlphaInfo.none.rawValue
                            : (CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: space, bitmapInfo: info) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return buf
        }
    }
}
