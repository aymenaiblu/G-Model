import Foundation
import simd

/// Global similarity registration (scale, rotation, translation) of one point set onto another: used to bring
/// cameras computed in a new Object Capture session into the frame of an existing model. Candidates from the two
/// principal-axis frames (24 orientations), 60 evenly spread orientations and the identity are each refined by trimmed ICP (voxel-grid nearest
/// neighbour, Horn's closed-form similarity, fixed then bounded scale); the best are refined at finer radii. Checked in
/// validation/registration/ (Python version of the same steps): 30 random cases, worst camera error 0.9% of the object.
enum CloudRegistration {
    struct Result {
        var transform: Similarity
        /// Trimmed mean distance after the fit, relative to the target's median radius (0.01 = 1%).
        var relativeError: Double
        var candidates: Int
        var accepted: Bool { relativeError <= CloudRegistration.acceptLimit }
    }

    /// Uniform grid for nearest-neighbour queries among the target points.
    struct Grid {
        let points: [SIMD3<Double>]
        let cell: Double
        private var cells: [SIMD3<Int32>: [Int32]] = [:]

        init(_ pts: [SIMD3<Double>], cell: Double) {
            points = pts
            self.cell = cell
            for (i, p) in pts.enumerated() { cells[key(p), default: []].append(Int32(i)) }
        }

        func key(_ p: SIMD3<Double>) -> SIMD3<Int32> {
            SIMD3(Int32(clamping: Int((p.x / cell).rounded(.down))), Int32(clamping: Int((p.y / cell).rounded(.down))),
                  Int32(clamping: Int((p.z / cell).rounded(.down))))
        }

        /// Nearest target point within one cell around the query (nil when none).
        func nearest(_ q: SIMD3<Double>) -> (index: Int, distance: Double)? {
            guard q.x.isFinite, q.y.isFinite, q.z.isFinite, abs(q.x / cell) < 1e9, abs(q.y / cell) < 1e9, abs(q.z / cell) < 1e9 else { return nil }
            let k = key(q)
            var best = Double.greatestFiniteMagnitude, bi = -1
            for dx in Int32(-1)...1 { for dy in Int32(-1)...1 { for dz in Int32(-1)...1 {
                guard let list = cells[SIMD3(k.x &+ dx, k.y &+ dy, k.z &+ dz)] else { continue }
                for i in list {
                    let d = simd_length_squared(points[Int(i)] - q)
                    if d < best { best = d; bi = Int(i) }
                }
            } } }
            return bi < 0 ? nil : (bi, best.squareRoot())
        }
    }

    /// Centroid, median distance to it, and principal axes (columns, largest first, right-handed).
    static func frame(_ P: [SIMD3<Double>]) -> (c: SIMD3<Double>, r: Double, axes: simd_double3x3) {
        let n = Double(P.count)
        let c = P.reduce(SIMD3<Double>.zero, +) / n
        var C = [[Double]](repeating: [0, 0, 0], count: 3)
        for p in P {
            let d = p - c
            for i in 0..<3 { for j in 0..<3 { C[i][j] += d[i] * d[j] } }
        }
        let (w, v) = CameraPnP.eigen(C)
        let order = (0..<3).sorted { w[$0] > w[$1] }
        var cols = order.map { k in SIMD3(v[0][k], v[1][k], v[2][k]) }
        if simd_dot(simd_cross(cols[0], cols[1]), cols[2]) < 0 { cols[2] = -cols[2] }
        let d = P.map { simd_length($0 - c) }.sorted()
        return (c, max(d[d.count / 2], 1e-12), simd_double3x3(columns: (cols[0], cols[1], cols[2])))
    }

    /// Median centre, then the mean of the 80% of points nearest to it; and the median distance to that centre.
    static func robustCentre(_ P: [SIMD3<Double>]) -> (c: SIMD3<Double>, r: Double) {
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        var c = SIMD3(median(P.map { $0.x }), median(P.map { $0.y }), median(P.map { $0.z }))
        for _ in 0..<2 {
            let d = P.map { simd_length($0 - c) }
            let th = d.sorted()[min(d.count - 1, Int(Double(d.count) * 0.8))]
            var sum = SIMD3<Double>.zero, n = 0.0
            for (p, dd) in zip(P, d) where dd <= th { sum += p; n += 1 }
            if n > 0 { c = sum / n }
        }
        return (c, max(median(P.map { simd_length($0 - c) }), 1e-12))
    }

    /// The 60 rotations of the icosahedral group: orientations spread evenly (largest gap about 44°).
    static func icosahedral() -> [simd_double3x3] {
        let phi = (1 + 5.0.squareRoot()) / 2
        var qs: [SIMD4<Double>] = []
        for i in 0..<4 { for sg in [1.0, -1.0] { var q = SIMD4<Double>.zero; q[i] = sg; qs.append(q) } }
        for a in [0.5, -0.5] { for b in [0.5, -0.5] { for c in [0.5, -0.5] { for d in [0.5, -0.5] { qs.append(SIMD4(a, b, c, d)) } } } }
        let base = [0, 0.5, phi / 2, 1 / (2 * phi)]
        var perms: [[Int]] = []
        func permute(_ a: [Int], _ k: Int) {
            if k == a.count { perms.append(a); return }
            var a = a
            for i in k..<a.count { a.swapAt(k, i); permute(a, k + 1); a.swapAt(k, i) }
        }
        permute([0, 1, 2, 3], 0)
        let even = perms.filter { p in
            var inv = 0
            for i in 0..<4 { for j in (i + 1)..<4 where p[i] > p[j] { inv += 1 } }
            return inv % 2 == 0
        }
        for p in even {
            for s1 in [1.0, -1.0] { for s2 in [1.0, -1.0] { for s3 in [1.0, -1.0] {
                let v = [base[0], base[1] * s1, base[2] * s2, base[3] * s3]
                qs.append(SIMD4(v[p[0]], v[p[1]], v[p[2]], v[p[3]]))
            } } }
        }
        var out: [simd_double3x3] = []
        var seen = Set<SIMD4<Int64>>()
        for var q in qs {
            if q[0] < 0 || (q[0] == 0 && (q[1] < 0 || (q[1] == 0 && (q[2] < 0 || (q[2] == 0 && q[3] < 0))))) { q = -q }
            let key = SIMD4<Int64>(Int64((q[0] * 1e6).rounded()), Int64((q[1] * 1e6).rounded()), Int64((q[2] * 1e6).rounded()), Int64((q[3] * 1e6).rounded()))
            if seen.contains(key) { continue }
            seen.insert(key)
            let (w, x, y, z) = (q[0], q[1], q[2], q[3])
            out.append(simd_double3x3(rows: [SIMD3(1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)),
                                             SIMD3(2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)),
                                             SIMD3(2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y))]))
        }
        return out
    }

    /// Trimmed ICP from a starting similarity. The scale stays fixed unless `freeScale` (then limited to 0.7–1.4 ×
    /// `sEst`), because a free scale can shrink the cloud onto a small dense patch, which also gives small distances.
    /// Returns the refined transform and the trimmed mean distance (unmatched points count as four cells).
    static func icp(_ src: [SIMD3<Double>], _ grid: Grid, start: Similarity, iterations: Int, keep: Double = 0.7,
                    freeScale: Bool = false, sEst: Double? = nil) -> (Similarity, Double) {
        var T = start
        let s0 = sEst ?? start.s
        for _ in 0..<iterations {
            var m: [(Int, Int, Double)] = []
            m.reserveCapacity(src.count)
            for (i, p) in src.enumerated() {
                if let nn = grid.nearest(T.apply(p)) { m.append((i, nn.index, nn.distance)) }
            }
            guard m.count >= 10 else { return (T, .greatestFiniteMagnitude) }
            m.sort { $0.2 < $1.2 }
            m = Array(m.prefix(max(10, Int(Double(m.count) * keep))))
            let a = m.map { src[$0.0] }, b = m.map { grid.points[$0.1] }
            guard let fit = SimilarityFit.horn(a, b), fit.transform.s.isFinite else { break }
            var s = T.s
            if freeScale { s = min(max(fit.transform.s, 0.7 * s0), 1.4 * s0) }
            let R = fit.transform.R
            let ma = a.reduce(SIMD3<Double>.zero, +) / Double(a.count), mb = b.reduce(SIMD3<Double>.zero, +) / Double(b.count)
            T.s = s
            T.R = R
            T.T = mb - s * (R * ma)
        }
        var d = src.map { p -> Double in grid.nearest(T.apply(p))?.distance ?? grid.cell * 4 }
        d.sort()
        let k = max(1, Int(Double(d.count) * keep))
        return (T, d.prefix(k).reduce(0, +) / Double(k))
    }

    static func evenSample(_ P: [SIMD3<Double>], _ n: Int) -> [SIMD3<Double>] {
        guard P.count > n else { return P }
        let step = Double(P.count) / Double(n)
        return (0..<n).map { P[Int(Double($0) * step)] }
    }

    /// Fits above this (trimmed mean distance / median radius) are rejected: in the validation tests correct fits
    /// stayed at or below 0.013 and wrong ones at or above 0.039.
    static let acceptLimit = 0.025

    /// Registers `source` onto `target`. Both are subsampled evenly for speed.
    static func register(source: [SIMD3<Double>], target: [SIMD3<Double>], cancel: (() -> Bool)? = nil) -> Result? {
        let S = evenSample(source.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, 1500)
        let D = evenSample(target.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, 40_000)
        guard S.count >= 20, D.count >= 20 else { return nil }
        let fs = frame(S), fd = frame(D)
        var starts = [Similarity()]                      // the same frame (identity) is always tried
        for perm in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            for sx in [1.0, -1.0] { for sy in [1.0, -1.0] { for sz in [1.0, -1.0] {
                var cols = [SIMD3<Double>](repeating: .zero, count: 3)
                let signs = [sx, sy, sz]
                for i in 0..<3 { var e = SIMD3<Double>.zero; e[perm[i]] = signs[i]; cols[i] = e }
                let P = simd_double3x3(columns: (cols[0], cols[1], cols[2]))
                guard simd_determinant(P) > 0 else { continue }
                var T = Similarity()
                T.s = fd.r / fs.r
                T.R = fd.axes * P * fs.axes.transpose
                T.T = fd.c - T.s * (T.R * fs.c)
                starts.append(T)
            } } }
        }
        // Orientations spread evenly, about robust centres (do not rely on the two clouds' axes agreeing).
        let rs = robustCentre(S), rd = robustCentre(D)
        for G in icosahedral() {
            var T = Similarity()
            T.s = rd.r / rs.r
            T.R = G
            T.T = rd.c - T.s * (G * rs.c)
            starts.append(T)
        }
        let coarse = Grid(D, cell: fd.r / 4)
        let Sc = stride(from: 0, to: S.count, by: max(1, S.count / 400)).map { S[$0] }
        var scored: [(Similarity, Double)] = []
        for st in starts {
            if cancel?() == true { return nil }
            scored.append(icp(Sc, coarse, start: st, iterations: 30, keep: 0.85))
        }
        scored.sort { $0.1 < $1.1 }
        let mid = Grid(D, cell: fd.r / 12), fine = Grid(D, cell: fd.r / 30)
        var stage: [(Similarity, Double)] = []
        for c in scored.prefix(20) {
            if cancel?() == true { return nil }
            stage.append(icp(S, mid, start: c.0, iterations: 15, freeScale: true, sEst: c.0.s))
        }
        stage.sort { $0.1 < $1.1 }
        var best: (Similarity, Double)?
        for c in stage.prefix(5) {
            if cancel?() == true { return nil }
            let r = icp(S, fine, start: c.0, iterations: 60, freeScale: true, sEst: c.0.s)
            if r.1 < (best?.1 ?? .greatestFiniteMagnitude) { best = r }
        }
        guard let b = best else { return nil }
        return Result(transform: b.0, relativeError: b.1 / fd.r, candidates: starts.count)
    }
}
