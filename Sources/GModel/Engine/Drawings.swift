import Foundation
import simd
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Orientation and drawing geometry. Ported 1:1 from the reference implementation tested on a
/// synthetic room with unknown pose and scale (up axis recovered exactly; traced outline about 0.1 m larger
/// than the true 6.30 × 4.30 m walls, i.e. +1.4% / +2.6%; door opening preserved).
enum Geometry {
    // MARK: Levelling

    /// Dominant plane by RANSAC on up to 200k points, refined by least squares on its inliers.
    /// Returns the unit normal pointing to the side most points lie on (the plane is the ground or floor).
    static func dominantPlane(_ pts: [SIMD3<Float>], iterations: Int = 400, seed: UInt64 = 1)
        -> (normal: SIMD3<Double>, d: Double, inlierShare: Double)? {
        guard pts.count >= 100 else { return nil }
        var rng = SplitMix(seed: seed)
        let sample: [SIMD3<Double>]
        if pts.count > 200_000 {
            sample = (0..<200_000).map { _ in SIMD3<Double>(pts[Int(rng.next() % UInt64(pts.count))]) }
        } else {
            sample = pts.map { SIMD3<Double>($0) }
        }
        var lo = sample[0], hi = sample[0]
        for p in sample { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let thr = 0.005 * simd_length(hi - lo)
        var best = (count: 0, n: SIMD3<Double>(0, 0, 1), d: 0.0)
        for _ in 0..<iterations {
            let a = sample[Int(rng.next() % UInt64(sample.count))]
            let b = sample[Int(rng.next() % UInt64(sample.count))]
            let c = sample[Int(rng.next() % UInt64(sample.count))]
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            if len < 1e-12 { continue }
            n /= len
            let d = -simd_dot(n, a)
            var cnt = 0
            for p in sample where abs(simd_dot(n, p) + d) < thr { cnt += 1 }
            if cnt > best.count { best = (cnt, n, d) }
        }
        guard best.count > 0 else { return nil }
        // Least-squares refinement: normal = eigenvector of the smallest eigenvalue of the inlier covariance.
        var inl: [SIMD3<Double>] = []
        for p in sample where abs(simd_dot(best.n, p) + best.d) < thr { inl.append(p) }
        var cen = SIMD3<Double>.zero
        for p in inl { cen += p }
        cen /= Double(inl.count)
        var C = simd_double3x3()
        for p in inl {
            let q = p - cen
            C += simd_double3x3(rows: [q * q.x, q * q.y, q * q.z])
        }
        var n = smallestEigenvector(C)
        var d = -simd_dot(n, cen)
        var side = 0.0
        for p in sample { side += simd_dot(n, p) + d }
        if side < 0 { n = -n; d = -d }
        return (n, d, Double(best.count) / Double(sample.count))
    }

    /// Smallest-eigenvalue eigenvector of a symmetric 3×3 matrix (Jacobi rotations).
    static func smallestEigenvector(_ M: simd_double3x3) -> SIMD3<Double> {
        var a = [[M[0][0], M[1][0], M[2][0]], [M[0][1], M[1][1], M[2][1]], [M[0][2], M[1][2], M[2][2]]]
        var v = [[1.0, 0, 0], [0, 1.0, 0], [0, 0, 1.0]]
        for _ in 0..<50 {
            var p = 0, q = 1
            var maxOff = abs(a[0][1])
            if abs(a[0][2]) > maxOff { maxOff = abs(a[0][2]); p = 0; q = 2 }
            if abs(a[1][2]) > maxOff { maxOff = abs(a[1][2]); p = 1; q = 2 }
            if maxOff < 1e-15 { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot(), s = t * c
            for k in 0..<3 {
                let akp = a[k][p], akq = a[k][q]
                a[k][p] = c * akp - s * akq
                a[k][q] = s * akp + c * akq
            }
            for k in 0..<3 {
                let apk = a[p][k], aqk = a[q][k]
                a[p][k] = c * apk - s * aqk
                a[q][k] = s * apk + c * aqk
            }
            for k in 0..<3 {
                let vkp = v[k][p], vkq = v[k][q]
                v[k][p] = c * vkp - s * vkq
                v[k][q] = s * vkp + c * vkq
            }
        }
        var idx = 0
        if a[1][1] < a[idx][idx] { idx = 1 }
        if a[2][2] < a[idx][idx] { idx = 2 }
        return simd_normalize(SIMD3(v[0][idx], v[1][idx], v[2][idx]))
    }

    /// Rotation taking unit vector n onto +Z (Rodrigues).
    static func rotationToZ(_ n0: SIMD3<Double>) -> simd_double3x3 {
        let n = simd_normalize(n0), z = SIMD3<Double>(0, 0, 1)
        let v = simd_cross(n, z), s = simd_length(v), c = simd_dot(n, z)
        if s < 1e-12 { return c > 0 ? matrix_identity_double3x3 : simd_double3x3(diagonal: SIMD3(1, -1, -1)) }
        let K = simd_double3x3(rows: [SIMD3(0, -v.z, v.y), SIMD3(v.z, 0, -v.x), SIMD3(-v.y, v.x, 0)])
        return matrix_identity_double3x3 + K + K * K * ((1 - c) / (s * s))
    }

    static func rotationZ(_ a: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(cos(a), -sin(a), 0), SIMD3(sin(a), cos(a), 0), SIMD3(0, 0, 1)])
    }

    static func rotationX90(_ k: Int) -> simd_double3x3 {
        let a = Double(k) * Double.pi / 2
        return simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, cos(a), -sin(a)), SIMD3(0, sin(a), cos(a))])
    }

    static func rotationY90(_ k: Int) -> simd_double3x3 {
        let a = Double(k) * Double.pi / 2
        return simd_double3x3(rows: [SIMD3(cos(a), 0, sin(a)), SIMD3(0, 1, 0), SIMD3(-sin(a), 0, cos(a))])
    }

    /// Yaw that turns the principal horizontal direction of the points onto +X.
    static func principalYaw(_ pts: [SIMD3<Float>]) -> Double {
        guard !pts.isEmpty else { return 0 }
        let stepN = max(1, pts.count / 200_000)
        var mx = 0.0, my = 0.0, n = 0.0
        var i = 0
        while i < pts.count { mx += Double(pts[i].x); my += Double(pts[i].y); n += 1; i += stepN }
        mx /= n; my /= n
        var sxx = 0.0, syy = 0.0, sxy = 0.0
        i = 0
        while i < pts.count {
            let dx = Double(pts[i].x) - mx, dy = Double(pts[i].y) - my
            sxx += dx * dx; syy += dy * dy; sxy += dx * dy
            i += stepN
        }
        // major-axis angle of the 2×2 covariance
        let angle = 0.5 * atan2(2 * sxy, sxx - syy)
        return -angle
    }

    // MARK: Slicing

    enum Cut: String, CaseIterable, Identifiable {
        case plan = "Plan (horizontal cut)"
        case sectionX = "Section A (cut across X)"
        case sectionY = "Section B (cut across Y)"
        var id: String { rawValue }
        var axis: Int { self == .plan ? 2 : (self == .sectionX ? 0 : 1) }
    }

    /// Points within thickness/2 of the cut plane, projected to the drawing plane.
    /// Plan: (X, Y). Section A: (Y, Z). Section B: (X, Z).
    static func slice(_ pts: [SIMD3<Float>], cut: Cut, center: Float, thickness: Float) -> [SIMD2<Float>] {
        let half = thickness / 2
        var out: [SIMD2<Float>] = []
        for p in pts {
            switch cut {
            case .plan: if abs(p.z - center) <= half { out.append(SIMD2(p.x, p.y)) }
            case .sectionX: if abs(p.x - center) <= half { out.append(SIMD2(p.y, p.z)) }
            case .sectionY: if abs(p.y - center) <= half { out.append(SIMD2(p.x, p.z)) }
            }
        }
        return out
    }

    // MARK: Outlines (raster → close → marching squares → stitch → Douglas–Peucker)

    struct Polyline {
        var points: [SIMD2<Double>]
        var closed: Bool
    }

    static func outlines(_ uv: [SIMD2<Float>], cell: Double, close: Int = 3, minCells: Int = 8,
                         simplify: Double = 1.0) -> [Polyline] {
        guard uv.count >= 3, cell > 0 else { return [] }
        var lo = SIMD2<Double>(Double(uv[0].x), Double(uv[0].y)), hi = lo
        for p in uv { let q = SIMD2<Double>(Double(p.x), Double(p.y)); lo = simd_min(lo, q); hi = simd_max(hi, q) }
        lo -= SIMD2(2 * cell, 2 * cell)
        let W = Int((hi.x - lo.x) / cell) + 4, H = Int((hi.y - lo.y) / cell) + 4
        guard W > 2, H > 2, W * H < 60_000_000 else { return [] }
        var g = [UInt8](repeating: 0, count: W * H)
        for p in uv {
            let x = Int((Double(p.x) - lo.x) / cell), y = Int((Double(p.y) - lo.y) / cell)
            if x >= 0, y >= 0, x < W, y < H { g[y * W + x] = 1 }
        }
        func grow(_ a: [UInt8]) -> [UInt8] {
            var h = a
            for y in 0..<H {
                for x in 0..<W where a[y * W + x] == 0 {
                    if (y > 0 && a[(y - 1) * W + x] != 0) || (y < H - 1 && a[(y + 1) * W + x] != 0)
                        || (x > 0 && a[y * W + x - 1] != 0) || (x < W - 1 && a[y * W + x + 1] != 0) { h[y * W + x] = 1 }
                }
            }
            return h
        }
        func shrink(_ a: [UInt8]) -> [UInt8] {
            var h = a
            for y in 0..<H {
                for x in 0..<W where a[y * W + x] != 0 {
                    if (y > 0 && a[(y - 1) * W + x] == 0) || (y < H - 1 && a[(y + 1) * W + x] == 0)
                        || (x > 0 && a[y * W + x - 1] == 0) || (x < W - 1 && a[y * W + x + 1] == 0) { h[y * W + x] = 0 }
                }
            }
            return h
        }
        for _ in 0..<close { g = grow(g) }
        for _ in 0..<max(0, close - 1) { g = shrink(g) }

        // Marching squares. Corners a(x,y) b(x+1,y) c(x+1,y+1) d(x,y+1); edge midpoints in half-cell units.
        typealias P = SIMD2<Int32>          // doubled coordinates so midpoints are integers
        var segs: [(P, P)] = []
        for y in 0..<(H - 1) {
            for x in 0..<(W - 1) {
                let a = Int(g[y * W + x]), b = Int(g[y * W + x + 1])
                let c = Int(g[(y + 1) * W + x + 1]), d = Int(g[(y + 1) * W + x])
                let code = a | (b << 1) | (c << 2) | (d << 3)
                if code == 0 || code == 15 { continue }
                let X = Int32(2 * x), Y = Int32(2 * y)
                let T = P(X + 1, Y), R = P(X + 2, Y + 1), B = P(X + 1, Y + 2), L = P(X, Y + 1)
                switch code {
                case 1: segs.append((L, T))
                case 2: segs.append((T, R))
                case 3: segs.append((L, R))
                case 4: segs.append((R, B))
                case 5: segs.append((L, T)); segs.append((R, B))
                case 6: segs.append((T, B))
                case 7: segs.append((L, B))
                case 8: segs.append((B, L))
                case 9: segs.append((B, T))
                case 10: segs.append((T, R)); segs.append((B, L))
                case 11: segs.append((B, R))
                case 12: segs.append((R, L))
                case 13: segs.append((R, T))
                case 14: segs.append((T, L))
                default: break
                }
            }
        }
        // Stitch segments into polylines.
        var adj: [P: [Int]] = [:]
        for (i, s) in segs.enumerated() {
            adj[s.0, default: []].append(i)
            adj[s.1, default: []].append(i)
        }
        var used = [Bool](repeating: false, count: segs.count)
        var result: [Polyline] = []
        for i in 0..<segs.count where !used[i] {
            used[i] = true
            var line: [P] = [segs[i].0, segs[i].1]
            for forward in [true, false] {
                while true {
                    let tip = forward ? line[line.count - 1] : line[0]
                    guard let j = adj[tip]?.first(where: { !used[$0] }) else { break }
                    used[j] = true
                    let other = segs[j].0 == tip ? segs[j].1 : segs[j].0
                    if forward { line.append(other) } else { line.insert(other, at: 0) }
                }
            }
            if line.count < minCells { continue }
            let closed = line.first == line.last
            let pts = line.map { SIMD2<Double>(Double($0.x) / 2, Double($0.y) / 2) }
            let simp = douglasPeucker(pts, eps: simplify)
            result.append(Polyline(points: simp.map { lo + $0 * cell }, closed: closed))
        }
        return result
    }

    static func douglasPeucker(_ pts: [SIMD2<Double>], eps: Double) -> [SIMD2<Double>] {
        guard pts.count >= 3 else { return pts }
        var keep = [Bool](repeating: false, count: pts.count)
        keep[0] = true; keep[pts.count - 1] = true
        var stack: [(Int, Int)] = [(0, pts.count - 1)]
        while let pair = stack.popLast() {
            let (s, e) = pair
            guard e > s + 1 else { continue }
            let a = pts[s], b = pts[e], ab = b - a
            let L = simd_length(ab)
            var maxD = -1.0, idx = s
            for k in (s + 1)..<e {
                let d = L < 1e-12 ? simd_length(pts[k] - a) : abs(ab.x * (pts[k].y - a.y) - ab.y * (pts[k].x - a.x)) / L
                if d > maxD { maxD = d; idx = k }
            }
            if maxD > eps {
                keep[idx] = true
                stack.append((s, idx)); stack.append((idx, e))
            }
        }
        return pts.indices.filter { keep[$0] }.map { pts[$0] }
    }

    // MARK: Export

    /// AutoCAD R12 ASCII DXF: OUTLINE layer as LINE entities, optional POINTS layer. Units set to metres when scaled.
    static func dxf(_ polys: [Polyline], points: [SIMD2<Float>], scale: Double, metres: Bool) -> String {
        var s: [String] = ["0", "SECTION", "2", "HEADER", "9", "$INSUNITS", "70", metres ? "6" : "0", "0", "ENDSEC",
                           "0", "SECTION", "2", "TABLES", "0", "TABLE", "2", "LAYER", "70", "2",
                           "0", "LAYER", "2", "OUTLINE", "70", "0", "62", "7", "6", "CONTINUOUS",
                           "0", "LAYER", "2", "POINTS", "70", "0", "62", "8", "6", "CONTINUOUS",
                           "0", "ENDTAB", "0", "ENDSEC", "0", "SECTION", "2", "ENTITIES"]
        func f(_ v: Double) -> String { String(format: "%.5f", v * scale) }
        for p in polys {
            guard p.points.count >= 2 else { continue }
            for k in 0..<(p.points.count - 1) {
                let a = p.points[k], b = p.points[k + 1]
                s += ["0", "LINE", "8", "OUTLINE", "10", f(a.x), "20", f(a.y), "30", "0.0", "11", f(b.x), "21", f(b.y), "31", "0.0"]
            }
        }
        let stepN = max(1, points.count / 200_000)
        var i = 0
        while i < points.count {
            s += ["0", "POINT", "8", "POINTS", "10", f(Double(points[i].x)), "20", f(Double(points[i].y)), "30", "0.0"]
            i += stepN
        }
        s += ["0", "ENDSEC", "0", "EOF"]
        return s.joined(separator: "\n") + "\n"
    }

    static func svg(_ polys: [Polyline], points: [SIMD2<Float>], scale: Double, metres: Bool, title: String) -> String {
        var lo = SIMD2<Double>(Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)
        var hi = -lo
        for p in points { let q = SIMD2<Double>(Double(p.x), Double(p.y)); lo = simd_min(lo, q); hi = simd_max(hi, q) }
        for pl in polys { for q in pl.points { lo = simd_min(lo, q); hi = simd_max(hi, q) } }
        if lo.x > hi.x { lo = .zero; hi = SIMD2(1, 1) }
        let span = max(hi.x - lo.x, hi.y - lo.y)
        let k = 1000 / max(span, 1e-9)       // drawing units per model unit
        let W = (hi.x - lo.x) * k + 80, H = (hi.y - lo.y) * k + 120
        func X(_ x: Double) -> Double { 40 + (x - lo.x) * k }
        func Y(_ y: Double) -> Double { H - 80 - (y - lo.y) * k }
        var o = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(Int(W)) \(Int(H))\" font-family=\"Helvetica\">\n"
        o += "<rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n<g fill=\"#9a9a9a\">\n"
        let stepN = max(1, points.count / 60_000)
        var i = 0
        while i < points.count {
            o += String(format: "<rect x=\"%.1f\" y=\"%.1f\" width=\"1\" height=\"1\"/>", X(Double(points[i].x)), Y(Double(points[i].y)))
            i += stepN
        }
        o += "\n</g>\n<g fill=\"none\" stroke=\"#000\" stroke-width=\"1.4\" stroke-linejoin=\"round\">\n"
        for pl in polys where pl.points.count >= 2 {
            let d = pl.points.map { String(format: "%.1f,%.1f", X($0.x), Y($0.y)) }.joined(separator: " ")
            o += "<polyline points=\"\(d)\"/>\n"
        }
        o += "</g>\n"
        // Scale bar
        if metres {
            let raw = span * scale / 5
            let nice = [0.1, 0.2, 0.5, 1, 2, 5, 10, 20, 50, 100].min { abs($0 - raw) < abs($1 - raw) } ?? 1
            let len = nice / scale * k
            let label = nice < 1 ? String(format: "%.1f", nice) : String(format: "%.0f", nice)
            o += String(format: "<g transform=\"translate(40,%.0f)\"><rect width=\"%.1f\" height=\"6\" fill=\"#000\"/><text y=\"24\" font-size=\"14\">0</text><text x=\"%.1f\" y=\"24\" font-size=\"14\" text-anchor=\"end\">",
                        H - 40, len, len) + label + " m</text></g>\n"
        }
        o += "<text x=\"40\" y=\"28\" font-size=\"16\">\(title)</text>\n</svg>\n"
        return o
    }

    /// Orthographic colour image looking down the cut axis (top view for plans, elevation for sections).
    static func orthoImage(_ pts: [SIMD3<Float>], colors: [SIMD3<UInt8>], view: Cut, pixels: Int) -> CGImage? {
        guard !pts.isEmpty, colors.count == pts.count else { return nil }
        func uvd(_ p: SIMD3<Float>) -> (Float, Float, Float) {
            switch view {
            case .plan: return (p.x, p.y, p.z)              // look down −Z: keep the highest point
            case .sectionX: return (p.y, p.z, -p.x)         // look along +X
            case .sectionY: return (p.x, p.z, p.y)          // look along −Y
            }
        }
        var lu = Float.greatestFiniteMagnitude, lv = lu, hu = -lu, hv = -lu
        for p in pts { let (u, v, _) = uvd(p); lu = min(lu, u); hu = max(hu, u); lv = min(lv, v); hv = max(hv, v) }
        let span = max(hu - lu, hv - lv)
        guard span > 0 else { return nil }
        let s = Float(pixels) / span
        let W = max(1, Int((hu - lu) * s) + 1), H = max(1, Int((hv - lv) * s) + 1)
        var depth = [Float](repeating: -Float.greatestFiniteMagnitude, count: W * H)
        var rgba = [UInt8](repeating: 255, count: W * H * 4)
        for (i, p) in pts.enumerated() {
            let (u, v, d) = uvd(p)
            let x = min(W - 1, Int((u - lu) * s)), y = min(H - 1, Int((hv - v) * s))
            let k = y * W + x
            if d > depth[k] {
                depth[k] = d
                let c = colors[i]
                rgba[k * 4] = c.x; rgba[k * 4 + 1] = c.y; rgba[k * 4 + 2] = c.z; rgba[k * 4 + 3] = 255
            }
        }
        guard let cf = CFDataCreate(nil, rgba, rgba.count), let prov = CGDataProvider(data: cf) else { return nil }
        return CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    @discardableResult
    static func writePNG(_ img: CGImage, to url: URL) -> Bool {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(d, img, nil)
        return CGImageDestinationFinalize(d)
    }
}

/// Small deterministic RNG so levelling gives the same answer every run.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
