import Foundation
import simd

/// Quadric-error mesh simplification (Garland & Heckbert) by half-edge collapse onto existing vertices,
/// so texture coordinates stay exact. Texture seams and open boundaries are locked, the link condition keeps
/// the surface manifold, and collapses that would turn a face by more than ~78° are refused.
/// Mirrors validation/decimation/decimate_lazy.py: at 10% of the faces of a doubly curved, noisy facade the mean
/// error was 4.7e-4 of the diagonal (max 3.4e-3), texture colour error p95 0.001, 2 of 1,050 faces flipped.
enum MeshSimplifier {
    struct Result {
        var keptVertices: [Int]          // indices into the input vertex array
        var faces: [SIMD3<UInt32>]       // indices into keptVertices
        var sourceFace: [Int]            // original face index of each output face (for materials)
    }

    private struct Entry { var cost: Double; var u: Int32; var v: Int32 }

    private struct Heap {
        var a: [Entry] = []
        var isEmpty: Bool { a.isEmpty }
        mutating func push(_ e: Entry) {
            a.append(e)
            var i = a.count - 1
            while i > 0 {
                let p = (i - 1) / 2
                if a[p].cost <= a[i].cost { break }
                a.swapAt(p, i)
                i = p
            }
        }
        mutating func pop() -> Entry? {
            guard !a.isEmpty else { return nil }
            let top = a[0]
            let last = a.removeLast()
            if !a.isEmpty {
                a[0] = last
                var i = 0
                let n = a.count
                while true {
                    let l = 2 * i + 1, r = l + 1
                    var m = i
                    if l < n && a[l].cost < a[m].cost { m = l }
                    if r < n && a[r].cost < a[m].cost { m = r }
                    if m == i { break }
                    a.swapAt(i, m)
                    i = m
                }
            }
            return top
        }
    }

    /// Symmetric 4×4 quadric: 10 values in the first lanes of a SIMD16 (no heap allocation).
    private struct Quadric {
        var q = SIMD16<Double>(repeating: 0)
        static func plane(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ w: Double) -> Quadric {
            var r = Quadric()
            r.q[0] = a * a * w; r.q[1] = a * b * w; r.q[2] = a * c * w; r.q[3] = a * d * w
            r.q[4] = b * b * w; r.q[5] = b * c * w; r.q[6] = b * d * w
            r.q[7] = c * c * w; r.q[8] = c * d * w; r.q[9] = d * d * w
            return r
        }
        static func + (l: Quadric, r: Quadric) -> Quadric { Quadric(q: l.q + r.q) }
        func error(_ p: SIMD3<Double>) -> Double {
            let x = p.x, y = p.y, z = p.z
            return q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x
                + q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y
                + q[7] * z * z + 2 * q[8] * z + q[9]
        }
    }

    static func simplify(positions P: [SIMD3<Double>], faces input: [SIMD3<UInt32>], targetFaces: Int,
                         lockBoundary: Bool = true, maxNormalTurnCos: Double = 0.2,
                         progress: ((Double) -> Void)? = nil) -> Result {
        let n = P.count
        var F = input.map { SIMD3<Int32>(Int32($0.x), Int32($0.y), Int32($0.z)) }
        // Weld by position: vertices sharing a position across a texture seam are locked.
        var groupOf = [Int](repeating: 0, count: n)
        var key: [SIMD3<Int64>: Int] = [:]
        for i in 0..<n {
            let k = SIMD3<Int64>(Int64((P[i].x * 1e7).rounded()), Int64((P[i].y * 1e7).rounded()), Int64((P[i].z * 1e7).rounded()))
            if let g = key[k] { groupOf[i] = g } else { groupOf[i] = key.count; key[k] = key.count }
        }
        var gcount = [Int](repeating: 0, count: key.count)
        for g in groupOf { gcount[g] += 1 }
        var locked = groupOf.map { gcount[$0] > 1 }
        if lockBoundary {
            var edgeCount: [SIMD2<Int>: Int] = [:]
            for f in F {
                let g = [groupOf[Int(f.x)], groupOf[Int(f.y)], groupOf[Int(f.z)]]
                for (a, b) in [(g[0], g[1]), (g[1], g[2]), (g[2], g[0])] {
                    edgeCount[SIMD2(min(a, b), max(a, b)), default: 0] += 1
                }
            }
            var boundary = [Bool](repeating: false, count: key.count)
            for (e, c) in edgeCount where c == 1 { boundary[e.x] = true; boundary[e.y] = true }
            for i in 0..<n where boundary[groupOf[i]] { locked[i] = true }
        }

        var Q = [Quadric](repeating: Quadric(), count: n)
        var alive = [Bool](repeating: true, count: F.count)
        var vf = [[Int32]](repeating: [], count: n)
        for (fi, f) in F.enumerated() {
            for v in [f.x, f.y, f.z] where !vf[Int(v)].contains(Int32(fi)) { vf[Int(v)].append(Int32(fi)) }
            let a = P[Int(f.x)], b = P[Int(f.y)], c = P[Int(f.z)]
            let nrm = simd_cross(b - a, c - a)
            let l = simd_length(nrm)
            if l < 1e-20 { continue }
            let nn = nrm / l
            let K = Quadric.plane(nn.x, nn.y, nn.z, -simd_dot(nn, a), l / 2)
            for v in [f.x, f.y, f.z] { Q[Int(v)] = Q[Int(v)] + K }
        }
        var dead = [Bool](repeating: false, count: n)

        func cost(_ u: Int, _ v: Int) -> Double { (Q[u] + Q[v]).error(P[v]) }
        func neighbours(_ x: Int) -> Set<Int32> {
            var s = Set<Int32>()
            for fi in vf[x] where alive[Int(fi)] {
                let f = F[Int(fi)]
                s.insert(f.x); s.insert(f.y); s.insert(f.z)
            }
            s.remove(Int32(x))
            return s
        }
        var heap = Heap()
        func push(_ u: Int, _ v: Int) {
            if !locked[u] { heap.push(Entry(cost: cost(u, v), u: Int32(u), v: Int32(v))) }
        }
        for u in 0..<n where !locked[u] {
            for v in neighbours(u) { push(u, Int(v)) }
        }

        var nf = F.count
        let startFaces = nf
        var iterations = 0
        while nf > targetFaces, let e = heap.pop() {
            iterations += 1
            if iterations % 20000 == 0 { progress?(Double(startFaces - nf) / Double(max(1, startFaces - targetFaces))) }
            let u = Int(e.u), v = Int(e.v)
            if dead[u] || dead[v] || locked[u] { continue }
            var shared: [Int] = []
            for fi in vf[u] where alive[Int(fi)] {
                let f = F[Int(fi)]
                if f.x == e.v || f.y == e.v || f.z == e.v { shared.append(Int(fi)) }
            }
            if shared.isEmpty { continue }
            let cn = cost(u, v)
            if cn > e.cost + 1e-12 * (1 + abs(cn)) {
                heap.push(Entry(cost: cn, u: e.u, v: e.v))
                continue
            }
            // Link condition: the only common neighbours of u and v are the opposite corners of the shared faces.
            var opp = Set<Int32>()
            for fi in shared { let f = F[fi]; opp.insert(f.x); opp.insert(f.y); opp.insert(f.z) }
            opp.remove(e.u); opp.remove(e.v)
            if neighbours(u).intersection(neighbours(v)) != opp { continue }
            // Flip check on the faces that move.
            var ok = true
            for fi in vf[u] where alive[Int(fi)] && !shared.contains(Int(fi)) {
                let f = F[Int(fi)]
                let o = [P[Int(f.x)], P[Int(f.y)], P[Int(f.z)]]
                let w = [f.x == e.u ? P[v] : o[0], f.y == e.u ? P[v] : o[1], f.z == e.u ? P[v] : o[2]]
                let n0 = simd_cross(o[1] - o[0], o[2] - o[0]), n1 = simd_cross(w[1] - w[0], w[2] - w[0])
                let l0 = simd_length(n0), l1 = simd_length(n1)
                if l1 < 1e-20 || simd_dot(n0, n1) / (l0 * l1 + 1e-30) < maxNormalTurnCos { ok = false; break }
            }
            if !ok { continue }
            for fi in shared { alive[fi] = false; nf -= 1 }
            for fi in vf[u] where alive[Int(fi)] {
                var f = F[Int(fi)]
                if f.x == e.u { f.x = e.v }
                if f.y == e.u { f.y = e.v }
                if f.z == e.u { f.z = e.v }
                F[Int(fi)] = f
                if !vf[v].contains(fi) { vf[v].append(fi) }
            }
            vf[u] = []
            dead[u] = true
            Q[v] = Q[v] + Q[u]
            vf[v] = vf[v].filter { alive[Int($0)] }
            for x in neighbours(v) { push(v, Int(x)); push(Int(x), v) }
        }

        var remap = [Int32](repeating: -1, count: n)
        var kept: [Int] = []
        var out: [SIMD3<UInt32>] = []
        var src: [Int] = []
        out.reserveCapacity(nf)
        for (fi, f) in F.enumerated() where alive[fi] {
            var g = SIMD3<UInt32>(0, 0, 0)
            for k in 0..<3 {
                let x = Int(f[k])
                if remap[x] < 0 { remap[x] = Int32(kept.count); kept.append(x) }
                g[k] = UInt32(remap[x])
            }
            out.append(g)
            src.append(fi)
        }
        progress?(1)
        return Result(keptVertices: kept, faces: out, sourceFace: src)
    }
}
