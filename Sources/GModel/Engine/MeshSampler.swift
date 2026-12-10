import Foundation
import CoreGraphics
import ImageIO
import simd

/// Samples a coloured point cloud from a textured OBJ mesh: points uniformly by surface area,
/// colour read from the material's diffuse texture (map_Kd) at the interpolated UV.
enum MeshSampler {
    struct Texture {
        let w: Int
        let h: Int
        let rgba: [UInt8]
        func color(_ uv: SIMD2<Float>) -> SIMD3<UInt8> {
            var u = uv.x - floor(uv.x), v = uv.y - floor(uv.y)
            if uv.x == 1 { u = 1 }
            if uv.y == 1 { v = 1 }
            let x = min(w - 1, max(0, Int(u * Float(w))))
            let y = min(h - 1, max(0, Int((1 - v) * Float(h))))     // OBJ v runs bottom-up
            let o = (y * w + x) * 4
            return SIMD3(rgba[o], rgba[o + 1], rgba[o + 2])
        }
    }

    static func loadTexture(_ url: URL) -> Texture? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? Texture(w: w, h: h, rgba: buf) : nil
    }

    /// Reads `newmtl` → `map_Kd` pairs.
    static func materials(_ mtl: URL) -> [String: URL] {
        guard let text = try? String(contentsOf: mtl, encoding: .utf8) ?? String(contentsOf: mtl, encoding: .isoLatin1) else { return [:] }
        var out: [String: URL] = [:]
        var current: String?
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("newmtl ") {
                current = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.lowercased().hasPrefix("map_kd "), let m = current {
                let file = line.split(separator: " ").last.map(String.init) ?? ""
                out[m] = mtl.deletingLastPathComponent().appendingPathComponent(file)
            }
        }
        return out
    }

    static func sample(objURL: URL, count: Int, seed: UInt64 = 7) throws -> PointCloud {
        let data = try Data(contentsOf: objURL)
        var v: [SIMD3<Float>] = []
        var vt: [SIMD2<Float>] = []
        // triangle: vertex indices, uv indices (-1 = none), material index (-1 = none)
        var tv: [SIMD3<Int32>] = []
        var tt: [SIMD3<Int32>] = []
        var tm: [Int16] = []
        var mtlFiles: [URL] = []
        var materialNames: [String] = []
        var currentMat: Int16 = -1

        var bytes = [CChar](repeating: 0, count: data.count + 1)
        data.withUnsafeBytes { raw in
            for i in 0..<data.count { bytes[i] = CChar(bitPattern: raw[i]) }
        }
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var p = base
            let end = base + data.count
            func skipSpaces() { while p < end && (p.pointee == 32 || p.pointee == 9) { p += 1 } }
            func toEOL() { while p < end && p.pointee != 10 { p += 1 } }
            func word() -> String {
                skipSpaces()
                let s = p
                while p < end && p.pointee != 10 && p.pointee != 13 { p += 1 }
                return String(decoding: UnsafeRawBufferPointer(start: s, count: p - s), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
            }
            func float() -> Float {
                var e: UnsafeMutablePointer<CChar>?
                let r = strtof(p, &e)
                if let e { p = UnsafePointer(e) }
                return r
            }
            func int() -> Int? {
                var e: UnsafeMutablePointer<CChar>?
                let r = strtol(p, &e, 10)
                guard let e, UnsafePointer(e) != p else { return nil }
                p = UnsafePointer(e)
                return r
            }
            while p < end {
                let c0 = p.pointee
                let c1: CChar = p + 1 < end ? (p + 1).pointee : 0
                if c0 == 118 && c1 == 32 {                   // "v "
                    p += 2
                    let x = float(), y = float(), z = float()
                    v.append(SIMD3(x, y, z))
                } else if c0 == 118 && c1 == 116 {           // "vt"
                    p += 2
                    let a = float(), b = float()
                    vt.append(SIMD2(a, b))
                } else if c0 == 102 && c1 == 32 {            // "f "
                    p += 2
                    var fv: [Int32] = []
                    var ft: [Int32] = []
                    while true {
                        skipSpaces()
                        guard p < end, p.pointee != 10, p.pointee != 13, let vi = int() else { break }
                        var ti = 0
                        if p < end && p.pointee == 47 {          // '/'
                            p += 1
                            if p < end && p.pointee != 47, let t = int() { ti = t }
                            if p < end && p.pointee == 47 { p += 1; _ = int() }   // normal index, unused
                        }
                        let vIndex = vi > 0 ? vi - 1 : v.count + vi
                        let tIndex = ti > 0 ? ti - 1 : (ti < 0 ? vt.count + ti : -1)
                        fv.append(Int32(vIndex))
                        ft.append(Int32(tIndex))
                    }
                    if fv.count >= 3 {
                        for k in 1..<(fv.count - 1) {      // fan triangulation
                            tv.append(SIMD3(fv[0], fv[k], fv[k + 1]))
                            tt.append(SIMD3(ft[0], ft[k], ft[k + 1]))
                            tm.append(currentMat)
                        }
                    }
                } else if c0 == 117 {                          // "usemtl"
                    let line = word()
                    if line.hasPrefix("usemtl") {
                        let name = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        if let i = materialNames.firstIndex(of: name) { currentMat = Int16(i) }
                        else { materialNames.append(name); currentMat = Int16(materialNames.count - 1) }
                    }
                } else if c0 == 109 {                          // "mtllib"
                    let line = word()
                    if line.hasPrefix("mtllib") {
                        let file = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        mtlFiles.append(objURL.deletingLastPathComponent().appendingPathComponent(file))
                    }
                }
                toEOL()
                if p < end { p += 1 }
            }
        }
        guard !tv.isEmpty, !v.isEmpty else { throw GModelError.noModel("The mesh has no faces.") }

        var texByName: [String: URL] = [:]
        for f in mtlFiles { texByName.merge(materials(f)) { a, _ in a } }
        var textures: [Texture?] = materialNames.map { name in texByName[name].flatMap(loadTexture) }
        if textures.isEmpty, let any = texByName.values.first { textures = [loadTexture(any)] }

        // Area-weighted triangle selection.
        let nt = tv.count
        var cum = [Double](repeating: 0, count: nt)
        var total = 0.0
        for i in 0..<nt {
            let t = tv[i]
            let a = v[Int(t.x)], b = v[Int(t.y)], c = v[Int(t.z)]
            total += Double(simd_length(simd_cross(b - a, c - a))) * 0.5
            cum[i] = total
        }
        guard total > 0 else { throw GModelError.noModel("The mesh has zero area.") }
        var rng = SplitMix(seed: seed)
        func unit() -> Float { Float(rng.next() >> 40) / Float(1 << 24) }
        var pos: [SIMD3<Float>] = []
        var col: [SIMD3<UInt8>] = []
        pos.reserveCapacity(count)
        col.reserveCapacity(count)
        let gray = SIMD3<UInt8>(200, 200, 200)
        for _ in 0..<count {
            let r = Double(unit()) * total
            var lo = 0, hi = nt - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if cum[mid] < r { lo = mid + 1 } else { hi = mid }
            }
            let t = tv[lo]
            let a = v[Int(t.x)], b = v[Int(t.y)], c = v[Int(t.z)]
            let r1 = unit().squareRoot(), r2 = unit()
            let wa = 1 - r1, wb = r1 * (1 - r2), wc = r1 * r2
            pos.append(a * wa + b * wb + c * wc)
            let m = Int(tm[lo])
            let uvi = tt[lo]
            if uvi.x >= 0, uvi.y >= 0, uvi.z >= 0, Int(uvi.x) < vt.count, Int(uvi.y) < vt.count, Int(uvi.z) < vt.count {
                let tex: Texture? = m >= 0 && m < textures.count ? textures[m] : textures.first ?? nil
                if let tex {
                    let uv = vt[Int(uvi.x)] * wa + vt[Int(uvi.y)] * wb + vt[Int(uvi.z)] * wc
                    col.append(tex.color(uv))
                } else { col.append(gray) }
            } else {
                col.append(gray)
            }
        }
        return PointCloud(positions: pos, colors: col, sourceCount: pos.count)
    }
}
