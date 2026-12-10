import Foundation
import simd
import ImageIO

/// A camera's intrinsics in COLMAP's models (pixels; top-left corner of the image is 0,0).
struct CameraIntrinsics: Codable, Equatable {
    var model: String
    var width: Int
    var height: Int
    var params: [Double]

    static let paramCount: [Int: (String, Int)] = [0: ("SIMPLE_PINHOLE", 3), 1: ("PINHOLE", 4), 2: ("SIMPLE_RADIAL", 4), 3: ("RADIAL", 5),
                                                   4: ("OPENCV", 8), 5: ("OPENCV_FISHEYE", 8), 6: ("FULL_OPENCV", 12), 7: ("FOV", 5),
                                                   8: ("SIMPLE_RADIAL_FISHEYE", 4), 9: ("RADIAL_FISHEYE", 5), 10: ("THIN_PRISM_FISHEYE", 12),
                                                   11: ("RAD_TAN_THIN_PRISM_FISHEYE", 16)]

    var singleFocal: Bool { ["SIMPLE_PINHOLE", "SIMPLE_RADIAL", "RADIAL", "FOV", "SIMPLE_RADIAL_FISHEYE", "RADIAL_FISHEYE"].contains(model) }
    var fx: Double { params.first ?? Double(max(width, height)) }
    var fy: Double { singleFocal ? fx : (params.count > 1 ? params[1] : fx) }
    var cx: Double { singleFocal ? (params.count > 1 ? params[1] : Double(width) / 2) : (params.count > 2 ? params[2] : Double(width) / 2) }
    var cy: Double { singleFocal ? (params.count > 2 ? params[2] : Double(height) / 2) : (params.count > 3 ? params[3] : Double(height) / 2) }
    /// Distortion terms after the focal length and principal point.
    var distortion: [Double] { Array(params.dropFirst(singleFocal ? 3 : 4)) }
    /// Focal length as a 35 mm-equivalent (the long side of the image taken as 36 mm).
    var focal35: Double { fx / Double(max(1, max(width, height))) * 36 }
    var verticalFOVDegrees: Double { 2 * atan(Double(height) / 2 / fy) * 180 / .pi }

    /// Pixel of a point in camera coordinates (x right, y down, z forward); nil behind the camera.
    func project(_ p: SIMD3<Double>) -> SIMD2<Double>? {
        guard p.z > 1e-9 else { return nil }
        var x = p.x / p.z, y = p.y / p.z
        let d = distortion
        switch model {
        case "SIMPLE_RADIAL", "RADIAL":
            let r2 = x * x + y * y
            let k = (d.first ?? 0) * r2 + (d.count > 1 ? d[1] * r2 * r2 : 0)
            x += x * k; y += y * k
        case "OPENCV", "FULL_OPENCV":
            let r2 = x * x + y * y
            let k1 = d.count > 0 ? d[0] : 0, k2 = d.count > 1 ? d[1] : 0, p1 = d.count > 2 ? d[2] : 0, p2 = d.count > 3 ? d[3] : 0
            let radial = k1 * r2 + k2 * r2 * r2
            let dx = 2 * p1 * x * y + p2 * (r2 + 2 * x * x), dy = p1 * (r2 + 2 * y * y) + 2 * p2 * x * y
            x = x + x * radial + dx; y = y + y * radial + dy
        default: break
        }
        return SIMD2(fx * x + cx, fy * y + cy)
    }

    /// A simple pinhole camera from EXIF (35 mm-equivalent focal length), or a 60° horizontal view when unknown.
    static func fromEXIF(_ url: URL) -> (CameraIntrinsics, known: Bool)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        var f = Double(max(w, h)) * 0.87, known = false
        if let f35 = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double, f35 > 0 { f = f35 / 36 * Double(max(w, h)); known = true }
        else if let f35 = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int, f35 > 0 { f = Double(f35) / 36 * Double(max(w, h)); known = true }
        return (CameraIntrinsics(model: "PINHOLE", width: w, height: h, params: [f, f, Double(w) / 2, Double(h) / 2]), known)
    }
}

/// One photo's camera: world→camera rotation R and translation t in the OpenCV/COLMAP convention
/// (x right, y down, z forward): x_cam = R·X + t. The centre is −Rᵀt.
struct CameraPose: Codable, Equatable, Identifiable {
    enum Source: String, Codable { case colmap = "COLMAP", objectCapture = "Object Capture", manual = "Control points" }
    var id: String { name }
    var name: String
    var source: Source
    var r: [Double]                 // row-major 3×3
    var t: [Double]
    var intrinsics: CameraIntrinsics
    var imageID: Int?
    var cameraID: Int?
    var observations: Int?          // 3D points seen (COLMAP)
    var meanError: Double?          // px
    var model: Int?                 // index of the COLMAP model (0 = largest)

    var R: simd_double3x3 {
        simd_double3x3(rows: [SIMD3(r[0], r[1], r[2]), SIMD3(r[3], r[4], r[5]), SIMD3(r[6], r[7], r[8])])
    }
    var T: SIMD3<Double> { SIMD3(t[0], t[1], t[2]) }
    var center: SIMD3<Double> { -(R.transpose * T) }
    func toCamera(_ X: SIMD3<Double>) -> SIMD3<Double> { R * X + T }
    func project(_ X: SIMD3<Double>) -> SIMD2<Double>? { intrinsics.project(toCamera(X)) }

    static func from(R: simd_double3x3, t: SIMD3<Double>, name: String, source: Source, intrinsics: CameraIntrinsics) -> CameraPose {
        let m = R.transpose
        return CameraPose(name: name, source: source,
                          r: [m[0].x, m[0].y, m[0].z, m[1].x, m[1].y, m[1].z, m[2].x, m[2].y, m[2].z],
                          t: [t.x, t.y, t.z], intrinsics: intrinsics)
    }

    static func quaternionToMatrix(w: Double, x: Double, y: Double, z: Double) -> simd_double3x3 {
        simd_double3x3(rows: [
            SIMD3(1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)),
            SIMD3(2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)),
            SIMD3(2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y))])
    }
}

/// The cameras (and, for COLMAP, the sparse points with their tracks) of a reconstruction.
struct SceneCameras {
    var poses: [CameraPose] = []
    var points: [SIMD3<Double>] = []
    var pointColors: [SIMD3<UInt8>] = []
    var pointIDs: [Int64] = []
    var tracks: [[(image: Int, index: Int)]] = []
    var imagePoints: [Int: [SIMD2<Double>]] = [:]       // image id → 2D keypoints (index = point2D index)
    var imageNames: [Int: String] = [:]
    var sourceDescription = ""

    func pose(named n: String) -> CameraPose? { poses.first { $0.name == n } }
}

// MARK: - COLMAP models (binary, no COLMAP needed)

/// Reads COLMAP models: cameras.bin, images.bin, points3D.bin (the format is unchanged in COLMAP 4).
/// Mirrors validation/cameras-and-control-points/colmap_bin.py, checked against pycolmap 4.2.
enum ColmapModelReader {
    private struct Reader {
        let d: Data
        var o = 0
        init(_ d: Data) { self.d = d }
        mutating func u64() throws -> UInt64 { try need(8); let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }; o += 8; return v }
        mutating func i64() throws -> Int64 { try need(8); let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: Int64.self) }; o += 8; return v }
        mutating func i32() throws -> Int32 { try need(4); let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: Int32.self) }; o += 4; return v }
        mutating func f64() throws -> Double { try need(8); let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: Double.self) }; o += 8; return v }
        mutating func u8() throws -> UInt8 { try need(1); let v = d[d.startIndex + o]; o += 1; return v }
        mutating func cstring() throws -> String {
            let start = o
            while o < d.count && d[d.startIndex + o] != 0 { o += 1 }
            try need(1)
            let s = String(decoding: d[(d.startIndex + start)..<(d.startIndex + o)], as: UTF8.self)
            o += 1
            return s
        }
        func need(_ n: Int) throws { if o + n > d.count { throw GModelError.unsupported("The COLMAP model file is truncated.") } }
    }

    static func read(_ folder: URL, model index: Int = 0) throws -> SceneCameras {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.appendingPathComponent("images.bin").path) else {
            if fm.fileExists(atPath: folder.appendingPathComponent("images.txt").path) { return try readText(folder, model: index) }
            throw GModelError.noModel("No COLMAP model (images.bin) in \(folder.lastPathComponent).")
        }
        // cameras
        var cams: [Int: CameraIntrinsics] = [:]
        var r = try Reader(Data(contentsOf: folder.appendingPathComponent("cameras.bin")))
        let nc = try Int(r.u64())
        for _ in 0..<nc {
            let cid = try Int(r.i32()), mid = try Int(r.i32())
            let w = try Int(r.u64()), h = try Int(r.u64())
            guard let pc = CameraIntrinsics.paramCount[mid] else { throw GModelError.unsupported("Unknown COLMAP camera model \(mid).") }
            let name = pc.0, k = pc.1
            var p: [Double] = []
            for _ in 0..<k { let v = try r.f64(); p.append(v) }
            cams[cid] = CameraIntrinsics(model: name, width: w, height: h, params: p)
        }
        // points (with tracks and errors)
        var sc = SceneCameras()
        var errorOf: [Int64: Double] = [:]
        if let pd = try? Data(contentsOf: folder.appendingPathComponent("points3D.bin")) {
            var q = Reader(pd)
            let n = try Int(q.u64())
            sc.points.reserveCapacity(n)
            for _ in 0..<n {
                let pid = try q.i64()
                let x = try q.f64(), y = try q.f64(), z = try q.f64()
                let c0 = try q.u8(), c1 = try q.u8(), c2 = try q.u8()
                let c = SIMD3<UInt8>(c0, c1, c2)
                let e = try q.f64()
                let L = try Int(q.u64())
                var tr: [(image: Int, index: Int)] = []
                tr.reserveCapacity(L)
                for _ in 0..<L {
                    let a = try Int(q.i32()), b = try Int(q.i32())
                    tr.append((a, b))
                }
                sc.pointIDs.append(pid)
                sc.points.append(SIMD3(x, y, z))
                sc.pointColors.append(c)
                sc.tracks.append(tr)
                errorOf[pid] = e
            }
        }
        // images
        var ri = try Reader(Data(contentsOf: folder.appendingPathComponent("images.bin")))
        let ni = try Int(ri.u64())
        for _ in 0..<ni {
            let iid = try Int(ri.i32())
            let qw = try ri.f64(), qx = try ri.f64(), qy = try ri.f64(), qz = try ri.f64()
            let tx = try ri.f64(), ty = try ri.f64(), tz = try ri.f64()
            let cid = try Int(ri.i32())
            let name = try ri.cstring()
            let m = try Int(ri.u64())
            var pts: [SIMD2<Double>] = []
            pts.reserveCapacity(m)
            var obs = 0
            var errSum = 0.0, errN = 0
            for _ in 0..<m {
                let x = try ri.f64(), y = try ri.f64(), pid = try ri.i64()
                pts.append(SIMD2(x, y))
                if pid >= 0 {
                    obs += 1
                    if let e = errorOf[pid] { errSum += e; errN += 1 }
                }
            }
            let intr = cams[cid] ?? CameraIntrinsics(model: "PINHOLE", width: 1000, height: 1000, params: [1000, 1000, 500, 500])
            var pose = CameraPose.from(R: CameraPose.quaternionToMatrix(w: qw, x: qx, y: qy, z: qz), t: SIMD3(tx, ty, tz),
                                       name: name, source: .colmap, intrinsics: intr)
            pose.imageID = iid
            pose.cameraID = cid
            pose.observations = obs
            pose.meanError = errN > 0 ? errSum / Double(errN) : nil
            pose.model = index
            sc.poses.append(pose)
            sc.imagePoints[iid] = pts
            sc.imageNames[iid] = name
        }
        sc.poses.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        sc.sourceDescription = "COLMAP model \(folder.lastPathComponent)"
        return sc
    }

    /// Text models (cameras.txt, images.txt, points3D.txt).
    static func readText(_ folder: URL, model index: Int) throws -> SceneCameras {
        var cams: [Int: CameraIntrinsics] = [:]
        let ct = try String(contentsOf: folder.appendingPathComponent("cameras.txt"), encoding: .utf8)
        for line in ct.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: " ")
            guard f.count >= 5, let id = Int(f[0]), let w = Int(f[2]), let h = Int(f[3]) else { continue }
            cams[id] = CameraIntrinsics(model: String(f[1]), width: w, height: h, params: f[4...].compactMap { Double($0) })
        }
        var sc = SceneCameras()
        var errorOf: [Int64: Double] = [:]
        if let pt = try? String(contentsOf: folder.appendingPathComponent("points3D.txt"), encoding: .utf8) {
            for line in pt.split(separator: "\n") where !line.hasPrefix("#") {
                let f = line.split(separator: " ")
                guard f.count >= 8, let pid = Int64(f[0]) else { continue }
                let v = f[1...7].compactMap { Double($0) }
                guard v.count == 7 else { continue }
                var tr: [(image: Int, index: Int)] = []
                var k = 8
                while k + 1 < f.count { if let a = Int(f[k]), let b = Int(f[k + 1]) { tr.append((a, b)) }; k += 2 }
                sc.pointIDs.append(pid)
                sc.points.append(SIMD3(v[0], v[1], v[2]))
                sc.pointColors.append(SIMD3(UInt8(clamping: Int(v[3])), UInt8(clamping: Int(v[4])), UInt8(clamping: Int(v[5]))))
                sc.tracks.append(tr)
                errorOf[pid] = v[6]
            }
        }
        let it = try String(contentsOf: folder.appendingPathComponent("images.txt"), encoding: .utf8)
        var header: [Substring]?
        for line in it.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("#") { continue }
            if let h = header {
                let f = line.split(separator: " ")
                var pts: [SIMD2<Double>] = []
                var obs = 0, errSum = 0.0, errN = 0
                var k = 0
                while k + 2 < f.count {
                    if let x = Double(f[k]), let y = Double(f[k + 1]), let pid = Int64(f[k + 2]) {
                        pts.append(SIMD2(x, y))
                        if pid >= 0 { obs += 1; if let e = errorOf[pid] { errSum += e; errN += 1 } }
                    }
                    k += 3
                }
                let v = h[1...7].compactMap { Double($0) }
                if let iid = Int(h[0]), let cid = Int(h[8]), v.count == 7 {
                    let name = h[9...].joined(separator: " ")
                    let intr = cams[cid] ?? CameraIntrinsics(model: "PINHOLE", width: 1000, height: 1000, params: [1000, 1000, 500, 500])
                    var pose = CameraPose.from(R: CameraPose.quaternionToMatrix(w: v[0], x: v[1], y: v[2], z: v[3]), t: SIMD3(v[4], v[5], v[6]),
                                               name: name, source: .colmap, intrinsics: intr)
                    pose.imageID = iid
                    pose.cameraID = cid
                    pose.observations = obs
                    pose.meanError = errN > 0 ? errSum / Double(errN) : nil
                    pose.model = index
                    sc.poses.append(pose)
                    sc.imagePoints[iid] = pts
                    sc.imageNames[iid] = name
                }
                header = nil
            } else {
                let f = line.split(separator: " ")
                if f.count >= 10 { header = f }
            }
        }
        sc.poses.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        sc.sourceDescription = "COLMAP model \(folder.lastPathComponent)"
        return sc
    }
}

// MARK: - Object Capture poses (saved by G-Model 1.3 runs)

struct ObjectCapturePoses: Codable {
    struct Entry: Codable {
        var name: String
        var rotation: [Float]       // quaternion (x, y, z, w), camera-to-world, RealityKit camera: looks along −Z, +Y up
        var translation: [Float]
    }
    var app = "\(AppInfo.name) — \(AppInfo.credit)"
    var note = "Camera-to-world poses from Apple Object Capture, in the frame of the exported model. Intrinsics are not reported by Object Capture; G-Model estimates them from EXIF."
    var poses: [Entry]

    /// Converts to the OpenCV convention used everywhere else in G-Model.
    func cameras(imagesFolder: URL) -> SceneCameras {
        var sc = SceneCameras()
        for e in poses where e.rotation.count == 4 && e.translation.count == 3 {
            let q = simd_quatd(ix: Double(e.rotation[0]), iy: Double(e.rotation[1]), iz: Double(e.rotation[2]), r: Double(e.rotation[3]))
            let Rcw = simd_double3x3(q) * simd_double3x3(diagonal: SIMD3(1, -1, -1))   // camera (OpenCV) → world
            let C = SIMD3<Double>(Double(e.translation[0]), Double(e.translation[1]), Double(e.translation[2]))
            let R = Rcw.transpose
            let intr = CameraIntrinsics.fromEXIF(imagesFolder.appendingPathComponent(e.name))?.0
                ?? CameraIntrinsics(model: "PINHOLE", width: 4000, height: 3000, params: [3480, 3480, 2000, 1500])
            sc.poses.append(CameraPose.from(R: R, t: -(R * C), name: e.name, source: .objectCapture, intrinsics: intr))
        }
        sc.poses.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        sc.sourceDescription = "Object Capture poses"
        return sc
    }
}

// MARK: - Pose from control points

/// Camera pose (and focal length when unknown) from 2D–3D control points: DLT on normalised data, RQ by
/// Gram–Schmidt, then Levenberg–Marquardt on reprojection error. Mirrors validation/cameras-and-control-points/pnp.py:
/// on 300 random cameras with 6–12 points and 1.5 px click noise, worst rotation error 0.19°, focal error 0.9%.
enum CameraPnP {
    struct Result {
        var R: simd_double3x3
        var t: SIMD3<Double>
        var focal: Double
        var residuals: [Double]
        var rms: Double { residuals.isEmpty ? 0 : (residuals.map { $0 * $0 }.reduce(0, +) / Double(residuals.count)).squareRoot() }
    }

    static func rodrigues(_ w: SIMD3<Double>) -> simd_double3x3 {
        let th = simd_length(w)
        let K: simd_double3x3
        if th < 1e-12 {
            K = simd_double3x3(rows: [SIMD3(0, -w.z, w.y), SIMD3(w.z, 0, -w.x), SIMD3(-w.y, w.x, 0)])
            return matrix_identity_double3x3 + K
        }
        let k = w / th
        K = simd_double3x3(rows: [SIMD3(0, -k.z, k.y), SIMD3(k.z, 0, -k.x), SIMD3(-k.y, k.x, 0)])
        return matrix_identity_double3x3 + sin(th) * K + (1 - cos(th)) * (K * K)
    }

    static func logR(_ R: simd_double3x3) -> SIMD3<Double> {
        // R[col][row]
        let tr = R[0][0] + R[1][1] + R[2][2]
        let c = max(-1, min(1, (tr - 1) / 2))
        let th = acos(c)
        if th < 1e-9 { return .zero }
        let w = SIMD3(R[1][2] - R[2][1], R[2][0] - R[0][2], R[0][1] - R[1][0]) / (2 * sin(th))
        return w * th
    }

    /// Cyclic Jacobi eigen-decomposition of a symmetric matrix (columns of v are eigenvectors).
    static func eigen(_ M: [[Double]]) -> ([Double], [[Double]]) {
        var a = M
        let n = a.count
        var v = (0..<n).map { i in (0..<n).map { j in i == j ? 1.0 : 0.0 } }
        for _ in 0..<60 {
            var off = 0.0
            for i in 0..<n { for j in (i + 1)..<n { off += a[i][j] * a[i][j] } }
            if off < 1e-24 { break }
            for p in 0..<n {
                for q in (p + 1)..<n where abs(a[p][q]) > 1e-300 {
                    let th = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (th >= 0 ? 1.0 : -1.0) / (abs(th) + (th * th + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0..<n { let akp = a[k][p], akq = a[k][q]; a[k][p] = c * akp - s * akq; a[k][q] = s * akp + c * akq }
                    for k in 0..<n { let apk = a[p][k], aqk = a[q][k]; a[p][k] = c * apk - s * aqk; a[q][k] = s * apk + c * aqk }
                    for k in 0..<n { let vkp = v[k][p], vkq = v[k][q]; v[k][p] = c * vkp - s * vkq; v[k][q] = s * vkp + c * vkq }
                }
            }
        }
        return ((0..<n).map { a[$0][$0] }, v)
    }

    /// Solves A x = b (small dense system) by Gaussian elimination with partial pivoting.
    static func solveLinear(_ A0: [[Double]], _ b0: [Double]) -> [Double]? {
        var A = A0, b = b0
        let n = b.count
        for c in 0..<n {
            var p = c
            for r in c..<n where abs(A[r][c]) > abs(A[p][c]) { p = r }
            if abs(A[p][c]) < 1e-300 { return nil }
            A.swapAt(c, p); b.swapAt(c, p)
            for r in (c + 1)..<max(c + 1, n) {
                let f = A[r][c] / A[c][c]
                if f == 0 { continue }
                for k in c..<n { A[r][k] -= f * A[c][k] }
                b[r] -= f * b[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = b[r]
            for k in (r + 1)..<max(r + 1, n) { s -= A[r][k] * x[k] }
            x[r] = s / A[r][r]
        }
        return x
    }

    static func project(_ R: simd_double3x3, _ t: SIMD3<Double>, _ f: Double, _ cx: Double, _ cy: Double, _ X: SIMD3<Double>) -> SIMD2<Double> {
        let Y = R * X + t
        return SIMD2(f * Y.x / Y.z + cx, f * Y.y / Y.z + cy)
    }

    /// `focal`: a known focal length (kept fixed), or nil to estimate it (needs well-spread points).
    static func solve(world X: [SIMD3<Double>], pixels x: [SIMD2<Double>], cx: Double, cy: Double, focal: Double? = nil) -> Result? {
        let n = X.count
        guard n >= 6, x.count == n else { return nil }
        // Normalisation
        let mx = x.reduce(.zero, +) / Double(n), mX = X.reduce(.zero, +) / Double(n)
        let sx = 2.0.squareRoot() / (x.map { simd_length($0 - mx) }.reduce(0, +) / Double(n))
        let sX = 3.0.squareRoot() / (X.map { simd_length($0 - mX) }.reduce(0, +) / Double(n))
        var A = [[Double]]()
        for i in 0..<n {
            let u = (x[i].x - mx.x) * sx, v = (x[i].y - mx.y) * sx
            let P = [(X[i].x - mX.x) * sX, (X[i].y - mX.y) * sX, (X[i].z - mX.z) * sX, 1.0]
            A.append([0, 0, 0, 0] + P.map { -$0 } + P.map { v * $0 })
            A.append(P + [0, 0, 0, 0] + P.map { -u * $0 })
        }
        var AtA = [[Double]](repeating: [Double](repeating: 0, count: 12), count: 12)
        for row in A { for i in 0..<12 { for j in 0..<12 { AtA[i][j] += row[i] * row[j] } } }
        let (vals, vecs) = eigen(AtA)
        var k = 0
        for i in 1..<12 where vals[i] < vals[k] { k = i }
        var p = [[Double]](repeating: [0, 0, 0, 0], count: 3)
        for r in 0..<3 { for c in 0..<4 { p[r][c] = vecs[r * 4 + c][k] } }
        // Denormalise: P = T⁻¹ · p · U
        let Ti: [[Double]] = [[1 / sx, 0, mx.x], [0, 1 / sx, mx.y], [0, 0, 1]]
        let U: [[Double]] = [[sX, 0, 0, -sX * mX.x], [0, sX, 0, -sX * mX.y], [0, 0, sX, -sX * mX.z], [0, 0, 0, 1]]
        var pu = [[Double]](repeating: [0, 0, 0, 0], count: 3)
        for r in 0..<3 { for c in 0..<4 { for k2 in 0..<4 { pu[r][c] += p[r][k2] * U[k2][c] } } }
        var Pm = [[Double]](repeating: [0, 0, 0, 0], count: 3)
        for r in 0..<3 { for c in 0..<4 { for k2 in 0..<3 { Pm[r][c] += Ti[r][k2] * pu[k2][c] } } }
        var M = simd_double3x3(rows: [SIMD3(Pm[0][0], Pm[0][1], Pm[0][2]), SIMD3(Pm[1][0], Pm[1][1], Pm[1][2]), SIMD3(Pm[2][0], Pm[2][1], Pm[2][2])])
        var p4 = SIMD3(Pm[0][3], Pm[1][3], Pm[2][3])
        if M.determinant < 0 { M = -1 * M; p4 = -p4 }
        // RQ by Gram–Schmidt from the last row.
        let m0 = SIMD3(M[0][0], M[1][0], M[2][0]), m1 = SIMD3(M[0][1], M[1][1], M[2][1]), m2 = SIMD3(M[0][2], M[1][2], M[2][2])
        let r3 = simd_normalize(m2)
        var r2 = m1 - simd_dot(m1, r3) * r3
        r2 = simd_normalize(r2)
        var r1 = m0 - simd_dot(m0, r3) * r3 - simd_dot(m0, r2) * r2
        r1 = simd_normalize(r1)
        var R = simd_double3x3(rows: [r1, r2, r3])
        var K = M * R.transpose
        let s = K[2][2]
        K = (1 / s) * K
        var t = K.inverse * (p4 / s)
        if R.determinant < 0 { R = -1 * R; t = -t }
        var f = focal ?? (abs(K[0][0]) + abs(K[1][1])) / 2
        if K[0][0] < 0 {
            let D = simd_double3x3(diagonal: SIMD3(-1, -1, 1))
            R = D * R; t = D * t
        }
        guard f.isFinite, f > 0, t.x.isFinite else { return nil }
        // Levenberg–Marquardt on (rotation vector, t, f).
        let fixF = focal != nil
        let np = fixF ? 6 : 7
        var params = [Double](repeating: 0, count: 7)
        let w0 = logR(R)
        params[0] = w0.x; params[1] = w0.y; params[2] = w0.z
        params[3] = t.x; params[4] = t.y; params[5] = t.z; params[6] = f
        func resid(_ q: [Double]) -> [Double] {
            let Rq = rodrigues(SIMD3(q[0], q[1], q[2])), tq = SIMD3(q[3], q[4], q[5])
            var out: [Double] = []
            out.reserveCapacity(2 * n)
            for i in 0..<n {
                let u = project(Rq, tq, q[6], cx, cy, X[i])
                out.append(u.x - x[i].x); out.append(u.y - x[i].y)
            }
            return out
        }
        var r = resid(params)
        var cost = r.map { $0 * $0 }.reduce(0, +)
        var lam = 1e-3
        for _ in 0..<60 {
            var J = [[Double]](repeating: [Double](repeating: 0, count: np), count: r.count)
            for k2 in 0..<np {
                let h = 1e-6 * max(1, abs(params[k2]))
                var d = params
                d[k2] += h
                let rd = resid(d)
                for i in 0..<r.count { J[i][k2] = (rd[i] - r[i]) / h }
            }
            var H = [[Double]](repeating: [Double](repeating: 0, count: np), count: np)
            var g = [Double](repeating: 0, count: np)
            for i in 0..<r.count {
                for a in 0..<np {
                    g[a] += J[i][a] * r[i]
                    for b in 0..<np { H[a][b] += J[i][a] * J[i][b] }
                }
            }
            var improved = false
            var stepNorm = 0.0
            while lam < 1e12 {
                var Hd = H
                for a in 0..<np { Hd[a][a] += lam * (H[a][a] + 1e-12) }
                guard let step = solveLinear(Hd, g.map { -$0 }) else { lam *= 10; continue }
                var trial = params
                for a in 0..<np { trial[a] += step[a] }
                let rt = resid(trial)
                let ct = rt.map { $0 * $0 }.reduce(0, +)
                if ct < cost {
                    params = trial; r = rt; cost = ct
                    lam = max(lam / 10, 1e-12)
                    stepNorm = step.map { $0 * $0 }.reduce(0, +).squareRoot()
                    improved = true
                    break
                }
                lam *= 10
            }
            if !improved || stepNorm < 1e-10 { break }
        }
        let Rf = rodrigues(SIMD3(params[0], params[1], params[2])), tf = SIMD3(params[3], params[4], params[5])
        let res = (0..<n).map { simd_length(project(Rf, tf, params[6], cx, cy, X[$0]) - x[$0]) }
        return Result(R: Rf, t: tf, focal: params[6], residuals: res)
    }
}
