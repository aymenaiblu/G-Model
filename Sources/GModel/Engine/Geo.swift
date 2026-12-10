import Foundation
import simd

/// WGS84 geodesy: geodetic ↔ ECEF ↔ local east-north-up (ENU), and UTM (Krüger series).
/// Mirrors validation/georeference/geo.py, checked against pyproj (ECEF exact, UTM within 0.05 mm).
enum Geo {
    static let a = 6378137.0
    static let f = 1 / 298.257223563
    static let e2 = f * (2 - f)

    static func ecef(lat: Double, lon: Double, h: Double) -> SIMD3<Double> {
        let la = lat * .pi / 180, lo = lon * .pi / 180
        let n = a / (1 - e2 * sin(la) * sin(la)).squareRoot()
        return SIMD3((n + h) * cos(la) * cos(lo), (n + h) * cos(la) * sin(lo), (n * (1 - e2) + h) * sin(la))
    }

    static func geodetic(_ p: SIMD3<Double>) -> (lat: Double, lon: Double, h: Double) {
        let lon = atan2(p.y, p.x)
        let r = (p.x * p.x + p.y * p.y).squareRoot()
        var lat = atan2(p.z, r * (1 - e2))
        var h = 0.0
        for _ in 0..<10 {
            let n = a / (1 - e2 * sin(lat) * sin(lat)).squareRoot()
            h = r / cos(lat) - n
            lat = atan2(p.z, r * (1 - e2 * n / (n + h)))
        }
        return (lat * 180 / .pi, lon * 180 / .pi, h)
    }

    /// Rows are the east, north and up unit vectors at (lat, lon), in ECEF.
    static func enuBasis(lat: Double, lon: Double) -> (e: SIMD3<Double>, n: SIMD3<Double>, u: SIMD3<Double>) {
        let la = lat * .pi / 180, lo = lon * .pi / 180
        return (SIMD3(-sin(lo), cos(lo), 0),
                SIMD3(-sin(la) * cos(lo), -sin(la) * sin(lo), cos(la)),
                SIMD3(cos(la) * cos(lo), cos(la) * sin(lo), sin(la)))
    }

    static func enu(lat: Double, lon: Double, h: Double, origin o: GeoPoint) -> SIMD3<Double> {
        let d = ecef(lat: lat, lon: lon, h: h) - ecef(lat: o.lat, lon: o.lon, h: o.h)
        let b = enuBasis(lat: o.lat, lon: o.lon)
        return SIMD3(simd_dot(d, b.e), simd_dot(d, b.n), simd_dot(d, b.u))
    }

    static func geodetic(enu p: SIMD3<Double>, origin o: GeoPoint) -> GeoPoint {
        let b = enuBasis(lat: o.lat, lon: o.lon)
        let g = geodetic(ecef(lat: o.lat, lon: o.lon, h: o.h) + p.x * b.e + p.y * b.n + p.z * b.u)
        return GeoPoint(lat: g.lat, lon: g.lon, h: g.h)
    }

    struct UTM { var easting: Double; var northing: Double; var zone: Int; var north: Bool
        var label: String { "\(zone)\(north ? "N" : "S")" }
    }

    static func utmZone(lon: Double) -> Int { Int(floor((lon + 180) / 6)) + 1 }

    /// UTM coordinates; `zone` forces a zone (keeps a whole model in one zone).
    static func utm(lat: Double, lon: Double, zone forced: Int? = nil) -> UTM {
        let zone = forced ?? utmZone(lon: lon)
        let lon0 = Double(zone * 6 - 183) * .pi / 180
        let n = f / (2 - f)
        let a1 = a / (1 + n) * (1 + n * n / 4 + n * n * n * n / 64)
        let al = [n / 2 - 2 * n * n / 3 + 5 * n * n * n / 16, 13 * n * n / 48 - 3 * n * n * n / 5, 61 * n * n * n / 240]
        let phi = lat * .pi / 180, lam = lon * .pi / 180 - lon0
        let e = e2.squareRoot()
        let t = sinh(atanh(sin(phi)) - e * atanh(e * sin(phi)))
        let xi = atan2(t, cos(lam))
        let eta = atanh(sin(lam) / (1 + t * t).squareRoot())
        var E = eta, N = xi
        for j in 0..<3 {
            let k = Double(2 * (j + 1))
            E += al[j] * cos(k * xi) * sinh(k * eta)
            N += al[j] * sin(k * xi) * cosh(k * eta)
        }
        let k0 = 0.9996
        return UTM(easting: 500000 + k0 * a1 * E, northing: (lat >= 0 ? 0 : 10000000) + k0 * a1 * N, zone: zone, north: lat >= 0)
    }
}

struct GeoPoint: Codable, Equatable {
    var lat: Double
    var lon: Double
    var h: Double
}

/// Similarity transform  y = s·R·x + t.
struct Similarity: Codable, Equatable {
    var s: Double = 1
    var r: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]   // row-major 3×3
    var t: [Double] = [0, 0, 0]

    var R: simd_double3x3 {
        get { simd_double3x3(rows: [SIMD3(r[0], r[1], r[2]), SIMD3(r[3], r[4], r[5]), SIMD3(r[6], r[7], r[8])]) }
        set {
            let m = newValue.transpose   // columns of the transpose are the rows
            r = [m[0].x, m[0].y, m[0].z, m[1].x, m[1].y, m[1].z, m[2].x, m[2].y, m[2].z]
        }
    }
    var T: SIMD3<Double> {
        get { SIMD3(t[0], t[1], t[2]) }
        set { t = [newValue.x, newValue.y, newValue.z] }
    }

    func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { s * (R * p) + T }

    /// Row-major 4×4 (for Cesium's Matrix4.fromRowMajorArray and the report).
    var rowMajor4x4: [Double] {
        let m = R
        return [s * m[0][0], s * m[1][0], s * m[2][0], t[0],
                s * m[0][1], s * m[1][1], s * m[2][1], t[1],
                s * m[0][2], s * m[1][2], s * m[2][2], t[2],
                0, 0, 0, 1]
    }

    /// Yaw of this transform's rotation about +Z, in degrees (counter-clockwise from +X).
    var yawDegrees: Double { atan2(R[0][1], R[0][0]) * 180 / .pi }
}

/// Least-squares similarity fits for control points. Checked against Umeyama (SVD) over 300 random cases
/// (max difference 1e-14) in validation/georeference/fit.py.
enum SimilarityFit {
    struct Result {
        var transform: Similarity
        var residuals: [Double]
        var rms: Double { residuals.isEmpty ? 0 : (residuals.map { $0 * $0 }.reduce(0, +) / Double(residuals.count)).squareRoot() }
    }

    /// Horn's closed-form quaternion method: 7 parameters (scale, rotation, translation). Needs 3+ points.
    static func horn(_ src: [SIMD3<Double>], _ dst: [SIMD3<Double>]) -> Result? {
        guard src.count >= 3, src.count == dst.count else { return nil }
        let n = Double(src.count)
        let ms = src.reduce(.zero, +) / n, md = dst.reduce(.zero, +) / n
        var S = [[Double]](repeating: [0, 0, 0], count: 3)
        var sxx = 0.0
        for (a, b) in zip(src, dst) {
            let x = a - ms, y = b - md
            sxx += simd_dot(x, x)
            for i in 0..<3 { for j in 0..<3 { S[i][j] += x[i] * y[j] } }
        }
        guard sxx > 1e-18 else { return nil }
        let (Sxx, Sxy, Sxz) = (S[0][0], S[0][1], S[0][2])
        let (Syx, Syy, Syz) = (S[1][0], S[1][1], S[1][2])
        let (Szx, Szy, Szz) = (S[2][0], S[2][1], S[2][2])
        let N: [[Double]] = [
            [Sxx + Syy + Szz, Syz - Szy, Szx - Sxz, Sxy - Syx],
            [Syz - Szy, Sxx - Syy - Szz, Sxy + Syx, Szx + Sxz],
            [Szx - Sxz, Sxy + Syx, -Sxx + Syy - Szz, Syz + Szy],
            [Sxy - Syx, Szx + Sxz, Syz + Szy, -Sxx - Syy + Szz]]
        let (w, v) = jacobi(N)
        var k = 0
        for i in 1..<4 where w[i] > w[k] { k = i }
        let q0 = v[0][k], qx = v[1][k], qy = v[2][k], qz = v[3][k]
        let R = simd_double3x3(rows: [
            SIMD3(q0 * q0 + qx * qx - qy * qy - qz * qz, 2 * (qx * qy - q0 * qz), 2 * (qx * qz + q0 * qy)),
            SIMD3(2 * (qy * qx + q0 * qz), q0 * q0 - qx * qx + qy * qy - qz * qz, 2 * (qy * qz - q0 * qx)),
            SIMD3(2 * (qz * qx - q0 * qy), 2 * (qz * qy + q0 * qx), q0 * q0 - qx * qx - qy * qy + qz * qz)])
        var num = 0.0
        for (a, b) in zip(src, dst) { num += simd_dot(b - md, R * (a - ms)) }
        let s = num / sxx
        var tr = Similarity()
        tr.s = s
        tr.R = R
        tr.T = md - s * (R * ms)
        let res = zip(src, dst).map { simd_length($1 - tr.apply($0)) }
        return Result(transform: tr, residuals: res)
    }

    /// 4-parameter plan fit plus height offset: keeps the model level (rotation about Z only). Needs 2+ points.
    static func plan(_ src: [SIMD3<Double>], _ dst: [SIMD3<Double>]) -> Result? {
        guard src.count >= 2, src.count == dst.count else { return nil }
        let n = Double(src.count)
        var am = SIMD2<Double>.zero, bm = SIMD2<Double>.zero
        for (a, b) in zip(src, dst) { am += SIMD2(a.x, a.y); bm += SIMD2(b.x, b.y) }
        am /= n; bm /= n
        // z = Σ B·conj(A) / Σ|A|²  (complex numbers)
        var re = 0.0, im = 0.0, den = 0.0
        for (a, b) in zip(src, dst) {
            let A = SIMD2(a.x, a.y) - am, B = SIMD2(b.x, b.y) - bm
            re += B.x * A.x + B.y * A.y
            im += B.y * A.x - B.x * A.y
            den += A.x * A.x + A.y * A.y
        }
        guard den > 1e-18 else { return nil }
        re /= den; im /= den
        let s = (re * re + im * im).squareRoot(), phi = atan2(im, re)
        var tz = 0.0
        for (a, b) in zip(src, dst) { tz += b.z - s * a.z }
        tz /= n
        var tr = Similarity()
        tr.s = s
        tr.R = simd_double3x3(rows: [SIMD3(cos(phi), -sin(phi), 0), SIMD3(sin(phi), cos(phi), 0), SIMD3(0, 0, 1)])
        let txy = bm - SIMD2(re * am.x - im * am.y, im * am.x + re * am.y)
        tr.T = SIMD3(txy.x, txy.y, tz)
        let res = zip(src, dst).map { simd_length($1 - tr.apply($0)) }
        return Result(transform: tr, residuals: res)
    }

    /// Symmetric eigen-decomposition by cyclic Jacobi rotations (columns of v are eigenvectors).
    static func jacobi(_ M: [[Double]]) -> ([Double], [[Double]]) {
        var a = M
        let n = a.count
        var v = (0..<n).map { i in (0..<n).map { j in i == j ? 1.0 : 0.0 } }
        for _ in 0..<100 {
            var p = 0, q = 1, m = 0.0
            for i in 0..<n { for j in (i + 1)..<n where abs(a[i][j]) > m { m = abs(a[i][j]); p = i; q = j } }
            if m < 1e-15 { break }
            let th = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (th >= 0 ? 1.0 : -1.0) / (abs(th) + (th * th + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot(), s = t * c
            for k in 0..<n { let akp = a[k][p], akq = a[k][q]; a[k][p] = c * akp - s * akq; a[k][q] = s * akp + c * akq }
            for k in 0..<n { let apk = a[p][k], aqk = a[q][k]; a[p][k] = c * apk - s * aqk; a[q][k] = s * apk + c * aqk }
            for k in 0..<n { let vkp = v[k][p], vkq = v[k][q]; v[k][p] = c * vkp - s * vkq; v[k][q] = s * vkp + c * vkq }
        }
        return ((0..<n).map { a[$0][$0] }, v)
    }
}

/// How the model's coordinates relate to the Earth: a WGS84 origin and the transform from model (world)
/// coordinates to local east-north-up metres at that origin.
struct Georeference: Codable, Equatable {
    enum Method: String, Codable { case pin = "Map pin", controlPoints = "Control points" }
    struct ControlPoint: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        var model: [Double]?          // picked model (world) point
        var lat: Double?
        var lon: Double?
        var h: Double?
        var residual: Double?
        var use = true
        var modelPoint: SIMD3<Double>? { model.map { SIMD3($0[0], $0[1], $0[2]) } }
    }

    var method: Method = .pin
    var origin = GeoPoint(lat: 30.1332, lon: 9.4969, h: 340)   // Ghadames old town (approximate)
    var headingDegrees: Double = 0      // clockwise from north, of the model's +Y axis
    var worldToENU = Similarity()
    var controlPoints: [ControlPoint] = []
    var rms: Double?
    var keepLevel = true
    var placeName: String = ""

    /// Pin method: model origin at the pin, model +Y turned to the heading, model units taken as metres.
    mutating func applyPin() {
        method = .pin
        var tr = Similarity()
        let a = -headingDegrees * .pi / 180     // clockwise heading → counter-clockwise rotation
        tr.R = simd_double3x3(rows: [SIMD3(cos(a), -sin(a), 0), SIMD3(sin(a), cos(a), 0), SIMD3(0, 0, 1)])
        worldToENU = tr
        rms = nil
    }

    /// Control-point method. ENU origin = first usable control point.
    mutating func fitControlPoints() -> String? {
        let use = controlPoints.filter { $0.use && $0.modelPoint != nil && $0.lat != nil && $0.lon != nil }
        let need = keepLevel ? 2 : 3
        guard use.count >= need else { return "Need at least \(need) control points with both a model point and latitude/longitude." }
        let o = GeoPoint(lat: use[0].lat!, lon: use[0].lon!, h: use[0].h ?? 0)
        let src = use.map { $0.modelPoint! }
        let dst = use.map { Geo.enu(lat: $0.lat!, lon: $0.lon!, h: $0.h ?? 0, origin: o) }
        guard let fit = keepLevel ? SimilarityFit.plan(src, dst) : SimilarityFit.horn(src, dst) else {
            return "The control points are degenerate (too close together or in a line)."
        }
        method = .controlPoints
        origin = o
        worldToENU = fit.transform
        headingDegrees = -fit.transform.yawDegrees
        rms = fit.rms
        var k = 0
        for i in controlPoints.indices {
            if controlPoints[i].use && controlPoints[i].modelPoint != nil && controlPoints[i].lat != nil && controlPoints[i].lon != nil {
                controlPoints[i].residual = fit.residuals[k]
                k += 1
            } else {
                controlPoints[i].residual = nil
            }
        }
        return nil
    }

    func enu(_ world: SIMD3<Double>) -> SIMD3<Double> { worldToENU.apply(world) }
    func geodetic(_ world: SIMD3<Double>) -> GeoPoint { Geo.geodetic(enu: enu(world), origin: origin) }
    var utmZone: Int { Geo.utmZone(lon: origin.lon) }
    func utm(_ world: SIMD3<Double>) -> (e: Double, n: Double, h: Double) {
        let g = geodetic(world)
        let u = Geo.utm(lat: g.lat, lon: g.lon, zone: utmZone)
        return (u.easting, u.northing, g.h)
    }
}
