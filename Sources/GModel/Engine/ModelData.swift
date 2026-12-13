import Foundation
import simd
import SceneKit
import AppKit

/// A loaded model (textured mesh or coloured point cloud). Arrays are never modified after loading:
/// edits (crop, delete) are masks kept by the workspace, and orientation/scale is a separate placement,
/// so every edit can be undone and exports always start from the original data.
final class ModelData {
    enum Kind { case mesh, cloud }
    struct Material {
        var name: String
        var texture: URL?
    }

    let kind: Kind
    let source: URL
    /// Raw coordinates = positions + origin (positions are re-centred for Float precision).
    let origin: SIMD3<Double>
    let positions: [SIMD3<Float>]
    let colors: [SIMD3<UInt8>]          // per vertex; empty when none
    let uvs: [SIMD2<Float>]             // per vertex, OBJ convention (v up); empty when none
    let faces: [SIMD3<UInt32>]
    let faceMaterial: [UInt16]          // per face; empty when one material
    let materials: [Material]
    let sourceCount: Int                // points in the file (clouds may be subsampled on load)
    var notes: [String] = []

    init(kind: Kind, source: URL, positions: [SIMD3<Float>], origin: SIMD3<Double> = .zero,
         colors: [SIMD3<UInt8>] = [], uvs: [SIMD2<Float>] = [], faces: [SIMD3<UInt32>] = [], faceMaterial: [UInt16] = [],
         materials: [Material] = [], sourceCount: Int? = nil) {
        // Re-centre at the bounding-box centre.
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let c = positions.isEmpty ? SIMD3<Float>.zero : (lo + hi) / 2
        self.kind = kind
        self.source = source
        self.origin = origin + SIMD3<Double>(c)
        self.positions = c == .zero ? positions : positions.map { $0 - c }
        self.colors = colors
        self.uvs = uvs
        // Faces must only use vertices that exist: some files (and some SceneKit imports) carry triangles whose
        // indices point past the vertex list. Those triangles are dropped here, once, for every loader.
        let n = UInt32(positions.count)
        var dropped = 0
        if faces.contains(where: { $0.x >= n || $0.y >= n || $0.z >= n }) {
            var f2: [SIMD3<UInt32>] = [], m2: [UInt16] = []
            f2.reserveCapacity(faces.count)
            let perFace = faceMaterial.count == faces.count
            for (i, f) in faces.enumerated() where f.x < n && f.y < n && f.z < n {
                f2.append(f)
                if perFace { m2.append(faceMaterial[i]) }
            }
            dropped = faces.count - f2.count
            self.faces = f2
            self.faceMaterial = perFace ? m2 : []
        } else {
            self.faces = faces
            self.faceMaterial = faceMaterial.count == faces.count ? faceMaterial : []
        }
        self.materials = materials
        self.sourceCount = sourceCount ?? positions.count
        if dropped > 0 {
            notes.append("\(dropped.formatted()) triangle\(dropped == 1 ? "" : "s") in the file referred to vertices that do not exist and were left out")
        }
    }

    var vertexCount: Int { positions.count }
    var faceCount: Int { faces.count }
    var hasTexture: Bool { !uvs.isEmpty && materials.contains { $0.texture != nil } }

    func bounds() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = positions.first else { return (.zero, .zero) }
        var hi = lo
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (lo, hi)
    }

    /// Area-weighted vertex normals.
    func vertexNormals() -> [SIMD3<Float>] {
        var n = [SIMD3<Float>](repeating: .zero, count: positions.count)
        let count = positions.count
        for f in faces where Int(f.x) < count && Int(f.y) < count && Int(f.z) < count {
            let a = positions[Int(f.x)], b = positions[Int(f.y)], c = positions[Int(f.z)]
            let fn = simd_cross(b - a, c - a)
            n[Int(f.x)] += fn; n[Int(f.y)] += fn; n[Int(f.z)] += fn
        }
        return n.map { let l = simd_length($0); return l > 0 ? $0 / l : SIMD3(0, 0, 1) }
    }

    // MARK: Loading

    /// Largest cloud read in full (G-Model › Settings › Point clouds); larger files are thinned evenly.
    static var maxCloudPoints: Int { PointBudget.loadLimit }

    static func load(_ url: URL) throws -> ModelData {
        switch url.pathExtension.lowercased() {
        case "obj":
            return try OBJReader.read(url)
        case "ply":
            if let c = PLY.headerCounts(url), c.faces > 0 { return try PLYMesh.read(url) }
            let cloud = try PLY.read(url, maxPoints: maxCloudPoints)
            let m = ModelData(kind: .cloud, source: url, positions: cloud.positions, colors: cloud.colors, sourceCount: cloud.sourceCount)
            if cloud.sourceCount > cloud.count {
                m.notes.append("Loaded \(cloud.count.formatted()) of \(cloud.sourceCount.formatted()) points (evenly subsampled). Exports contain the loaded points. To load more, raise the limit in G-Model › Settings › Point clouds and open the file again.")
            }
            return m
        case "e57":
            let r = try E57Reader.read(url, maxPoints: maxCloudPoints)
            let m = cloud(url, r)
            m.notes.append("\(r.scans) scan\(r.scans == 1 ? "" : "s") in the E57 file, with their poses applied")
            return m
        case "pts", "xyz", "txt", "csv":
            return cloud(url, try ASCIIPointReader.read(url, maxPoints: maxCloudPoints))
        case "rcs", "rcp":
            throw GModelError.unsupported("\(url.lastPathComponent) is an Autodesk ReCap file. RCS and RCP are closed formats that only Autodesk software can read. "
                + "In ReCap Pro, open the project and choose Export, then E57 (or PTS), and open that file in G-Model.")
        case let e where ModelIOReader.extensions.contains(e):
            // Model I/O first (what Preview and Quick Look use); SceneKit as a fallback.
            do { return try ModelIOReader.read(url) } catch { return try SceneReader.read(url) }
        default:
            return try SceneReader.read(url)
        }
    }

    /// Point cloud from Double coordinates, re-centred before conversion to Float (scanner files are often in
    /// survey coordinates with large values). The offset is kept in `origin` for "source coordinates" exports.
    static func cloud(_ url: URL, _ r: E57Reader.Result) -> ModelData {
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in r.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let c = (lo + hi) / 2
        let m = ModelData(kind: .cloud, source: url, positions: r.positions.map { SIMD3<Float>($0 - c) }, origin: c,
                          colors: r.colors, sourceCount: r.total)
        if r.total > r.positions.count {
            m.notes.append("Loaded \(r.positions.count.formatted()) of \(r.total.formatted()) points (evenly thinned). Exports contain the loaded points.")
        }
        return m
    }
}

// MARK: - OBJ

enum OBJReader {
    /// OBJ with materials: vertices are made unique per (position, texture coordinate) pair, as glTF needs.
    static func read(_ url: URL) throws -> ModelData {
        let data = try Data(contentsOf: url)
        var v: [SIMD3<Double>] = []
        var vc: [SIMD3<UInt8>] = []
        var vt: [SIMD2<Float>] = []
        var corners: [Int64: UInt32] = [:]
        var outP: [SIMD3<Double>] = []
        var outUV: [SIMD2<Float>] = []
        var outC: [SIMD3<UInt8>] = []
        var faces: [SIMD3<UInt32>] = []
        var faceMat: [UInt16] = []
        var mtlFiles: [URL] = []
        var materialNames: [String] = []
        var currentMat: UInt16 = 0
        var anyTexcoord = false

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
            func rest() -> String {
                skipSpaces()
                let s = p
                while p < end && p.pointee != 10 && p.pointee != 13 { p += 1 }
                return String(decoding: UnsafeRawBufferPointer(start: s, count: p - s), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
            }
            func number() -> Double? {
                skipSpaces()
                var e: UnsafeMutablePointer<CChar>?
                let r = strtod(p, &e)
                guard let e, UnsafePointer(e) != p else { return nil }
                p = UnsafePointer(e)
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
                if c0 == 118 && c1 == 32 {                                   // "v x y z [r g b]"
                    p += 2
                    let x = number() ?? 0, y = number() ?? 0, z = number() ?? 0
                    v.append(SIMD3(x, y, z))
                    if let r = number(), let g = number(), let b = number() {
                        let k: Double = (r > 1 || g > 1 || b > 1) ? 1 : 255
                        vc.append(SIMD3(UInt8(clamping: Int(r * k)), UInt8(clamping: Int(g * k)), UInt8(clamping: Int(b * k))))
                    }
                } else if c0 == 118 && c1 == 116 {                           // "vt u v"
                    p += 2
                    let a = number() ?? 0, b = number() ?? 0
                    vt.append(SIMD2(Float(a), Float(b)))
                } else if c0 == 102 && c1 == 32 {                            // "f a/b/c ..."
                    p += 2
                    var fv: [UInt32] = []
                    while true {
                        skipSpaces()
                        guard p < end, p.pointee != 10, p.pointee != 13, let vi = int() else { break }
                        var ti = 0
                        if p < end && p.pointee == 47 {
                            p += 1
                            if p < end && p.pointee != 47, let t = int() { ti = t }
                            if p < end && p.pointee == 47 { p += 1; _ = int() }
                        }
                        let vIndex = vi > 0 ? vi - 1 : v.count + vi
                        let tIndex = ti > 0 ? ti - 1 : (ti < 0 ? vt.count + ti : -1)
                        guard vIndex >= 0 && vIndex < v.count else { continue }
                        let key = Int64(vIndex) << 32 | Int64(UInt32(bitPattern: Int32(tIndex)))
                        if let idx = corners[key] {
                            fv.append(idx)
                        } else {
                            let idx = UInt32(outP.count)
                            corners[key] = idx
                            outP.append(v[vIndex])
                            if vIndex < vc.count { outC.append(vc[vIndex]) }
                            if tIndex >= 0 && tIndex < vt.count { outUV.append(vt[tIndex]); anyTexcoord = true }
                            else { outUV.append(.zero) }
                            fv.append(idx)
                        }
                    }
                    if fv.count >= 3 {
                        for k in 1..<(fv.count - 1) {
                            faces.append(SIMD3(fv[0], fv[k], fv[k + 1]))
                            faceMat.append(currentMat)
                        }
                    }
                } else if c0 == 117 {                                         // "usemtl name"
                    let line = rest()
                    if line.hasPrefix("usemtl") {
                        let name = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        if let i = materialNames.firstIndex(of: name) { currentMat = UInt16(i) }
                        else { materialNames.append(name); currentMat = UInt16(materialNames.count - 1) }
                    }
                } else if c0 == 109 {                                         // "mtllib file"
                    let line = rest()
                    if line.hasPrefix("mtllib") {
                        let file = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        mtlFiles.append(url.deletingLastPathComponent().appendingPathComponent(file))
                    }
                }
                toEOL()
                if p < end { p += 1 }
            }
        }
        guard !faces.isEmpty else {
            if !v.isEmpty {   // an OBJ point cloud
                let pos = v.map { SIMD3<Float>($0) }
                return ModelData(kind: .cloud, source: url, positions: pos, colors: vc.count == v.count ? vc : [])
            }
            throw GModelError.noModel("The OBJ file has no faces.")
        }
        var texByName: [String: URL] = [:]
        for f in mtlFiles { texByName.merge(MeshSampler.materials(f)) { a, _ in a } }
        var mats = materialNames.map { ModelData.Material(name: $0, texture: texByName[$0]) }
        if mats.isEmpty { mats = [ModelData.Material(name: "default", texture: texByName.values.first)] }
        return make(url: url, positions: outP, colors: outC.count == outP.count ? outC : [],
                    uvs: anyTexcoord ? outUV : [], faces: faces, faceMaterial: mats.count > 1 ? faceMat : [], materials: mats)
    }

    /// Re-centres in Double before converting to Float (georeferenced OBJs can have large coordinates).
    static func make(url: URL, positions: [SIMD3<Double>], colors: [SIMD3<UInt8>], uvs: [SIMD2<Float>],
                     faces: [SIMD3<UInt32>], faceMaterial: [UInt16], materials: [ModelData.Material]) -> ModelData {
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let c = positions.isEmpty ? SIMD3<Double>.zero : (lo + hi) / 2
        return ModelData(kind: .mesh, source: url, positions: positions.map { SIMD3<Float>($0 - c) }, origin: c,
                         colors: colors, uvs: uvs, faces: faces, faceMaterial: faceMaterial, materials: materials)
    }
}

// MARK: - PLY mesh

enum PLYMesh {
    /// PLY with a face element (OpenMVS meshes, Blender / CloudCompare exports): ASCII or binary.
    static func read(_ url: URL) throws -> ModelData {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard let endRange = data.range(of: Data("end_header".utf8)),
              let header = String(data: data[data.startIndex..<endRange.lowerBound], encoding: .ascii) else { throw PLYError.notPLY }
        var bodyStart = endRange.upperBound
        while bodyStart < data.count && (data[bodyStart] == 0x0D || data[bodyStart] == 0x0A) {
            bodyStart += 1
            if data[bodyStart - 1] == 0x0A { break }
        }
        struct Prop { var name: String; var type: String; var list: Bool; var countType: String }
        struct Element { var name: String; var count: Int; var props: [Prop] }
        var format = ""
        var elements: [Element] = []
        for line in header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let t = line.split(separator: " ").map(String.init)
            guard let k = t.first else { continue }
            if k == "format", t.count >= 2 { format = t[1] }
            else if k == "element", t.count >= 3 { elements.append(Element(name: t[1], count: Int(t[2]) ?? 0, props: [])) }
            else if k == "property", !elements.isEmpty {
                if t.count >= 5, t[1] == "list" { elements[elements.count - 1].props.append(Prop(name: t[4], type: t[3], list: true, countType: t[2])) }
                else if t.count >= 3 { elements[elements.count - 1].props.append(Prop(name: t[2], type: t[1], list: false, countType: "")) }
            }
        }
        var pos: [SIMD3<Double>] = []
        var col: [SIMD3<UInt8>] = []
        var faces: [SIMD3<UInt32>] = []
        func colorByte(_ v: Double, _ type: String) -> UInt8 {
            if type.hasPrefix("float") || type == "double" { return UInt8(clamping: Int((v * 255).rounded())) }
            return UInt8(clamping: Int(v))
        }
        if format == "ascii" {
            guard let body = String(data: data[bodyStart...], encoding: .ascii) else { throw PLYError.truncated }
            var lines = body.split(separator: "\n", omittingEmptySubsequences: true).makeIterator()
            for el in elements {
                for _ in 0..<el.count {
                    guard let line = lines.next() else { throw PLYError.truncated }
                    let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }).map { Double($0) ?? 0 }
                    var j = 0
                    var vals: [String: Double] = [:]
                    var list: [Double] = []
                    for p in el.props {
                        if p.list {
                            let c = j < f.count ? Int(f[j]) : 0
                            if p.name == "vertex_indices" || p.name == "vertex_index" { list = Array(f[min(f.count, j + 1)..<min(f.count, j + 1 + c)]) }
                            j += 1 + c
                        } else { vals[p.name] = j < f.count ? f[j] : 0; j += 1 }
                    }
                    if el.name == "vertex" {
                        pos.append(SIMD3(vals["x"] ?? 0, vals["y"] ?? 0, vals["z"] ?? 0))
                        if let r = vals["red"], let g = vals["green"], let b = vals["blue"] {
                            let t = el.props.first(where: { $0.name == "red" })?.type ?? "uchar"
                            col.append(SIMD3(colorByte(r, t), colorByte(g, t), colorByte(b, t)))
                        }
                    } else if el.name == "face", list.count >= 3 {
                        for k in 1..<(list.count - 1) { faces.append(SIMD3(UInt32(list[0]), UInt32(list[k]), UInt32(list[k + 1]))) }
                    }
                }
            }
        } else if format.hasPrefix("binary") {
            let big = format == "binary_big_endian"
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                var o = bodyStart
                func read(_ t: String) throws -> Double {
                    guard let s = PLY.size(t), o + s <= raw.count else { throw PLYError.truncated }
                    let ptr = base + o
                    o += s
                    switch t {
                    case "char", "int8": return Double(ptr.load(as: Int8.self))
                    case "uchar", "uint8": return Double(ptr.load(as: UInt8.self))
                    case "short", "int16": let v = ptr.loadUnaligned(as: Int16.self); return Double(big ? v.byteSwapped : v)
                    case "ushort", "uint16": let v = ptr.loadUnaligned(as: UInt16.self); return Double(big ? v.byteSwapped : v)
                    case "int", "int32": let v = ptr.loadUnaligned(as: Int32.self); return Double(big ? v.byteSwapped : v)
                    case "uint", "uint32": let v = ptr.loadUnaligned(as: UInt32.self); return Double(big ? v.byteSwapped : v)
                    case "float", "float32": let v = ptr.loadUnaligned(as: UInt32.self); return Double(Float(bitPattern: big ? v.byteSwapped : v))
                    default: let v = ptr.loadUnaligned(as: UInt64.self); return Double(bitPattern: big ? v.byteSwapped : v)
                    }
                }
                for el in elements {
                    let ix = el.props.firstIndex(where: { $0.name == "x" })
                    let iy = el.props.firstIndex(where: { $0.name == "y" })
                    let iz = el.props.firstIndex(where: { $0.name == "z" })
                    let ir = el.props.firstIndex(where: { $0.name == "red" })
                    let ig = el.props.firstIndex(where: { $0.name == "green" })
                    let ib = el.props.firstIndex(where: { $0.name == "blue" })
                    var vals = [Double](repeating: 0, count: el.props.count)
                    for _ in 0..<el.count {
                        var list: [UInt32] = []
                        for (pi, p) in el.props.enumerated() {
                            if p.list {
                                let cv = try read(p.countType)
                                let c = Int(cv)
                                if p.name == "vertex_indices" || p.name == "vertex_index" {
                                    list.reserveCapacity(c)
                                    for _ in 0..<c {
                                        let iv = try read(p.type)
                                        list.append(UInt32(max(0, iv)))
                                    }
                                } else {
                                    guard let s = PLY.size(p.type) else { throw PLYError.unsupported(p.type) }
                                    o += c * s
                                }
                            } else { vals[pi] = try read(p.type) }
                        }
                        if el.name == "vertex", let ix, let iy, let iz {
                            pos.append(SIMD3(vals[ix], vals[iy], vals[iz]))
                            if let ir, let ig, let ib {
                                let t = el.props[ir].type
                                col.append(SIMD3(colorByte(vals[ir], t), colorByte(vals[ig], t), colorByte(vals[ib], t)))
                            }
                        } else if el.name == "face", list.count >= 3 {
                            for k in 1..<(list.count - 1) { faces.append(SIMD3(list[0], list[k], list[k + 1])) }
                        }
                    }
                }
            }
        } else {
            throw PLYError.unsupported("format \(format)")
        }
        let n = UInt32(pos.count)
        faces = faces.filter { $0.x < n && $0.y < n && $0.z < n }
        guard !faces.isEmpty else { throw GModelError.noModel("The PLY mesh has no valid faces.") }
        return OBJReader.make(url: url, positions: pos, colors: col.count == pos.count ? col : [], uvs: [], faces: faces,
                              faceMaterial: [], materials: [ModelData.Material(name: "default", texture: nil)])
    }
}

// MARK: - USDZ, USD, SCN, DAE, STL, ABC via SceneKit

enum SceneReader {
    static func read(_ url: URL) throws -> ModelData {
        let scene = try SCNScene(url: url, options: [.checkConsistency: false])
        var pos: [SIMD3<Double>] = []
        var uvs: [SIMD2<Float>] = []
        var faces: [SIMD3<UInt32>] = []
        var faceMat: [UInt16] = []
        var mats: [ModelData.Material] = []
        var anyUV = false
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gmodel-textures-\(UUID().uuidString)", isDirectory: true)

        scene.rootNode.enumerateHierarchy { node, _ in
            guard let g = node.geometry, let vs = g.sources(for: .vertex).first else { return }
            let world = node.simdWorldTransform
            let base = UInt32(pos.count)
            let verts = floats(vs)
            for v in verts {
                let w = world * SIMD4<Float>(v.x, v.y, v.z, 1)
                pos.append(SIMD3<Double>(Double(w.x), Double(w.y), Double(w.z)))
            }
            if let ts = g.sources(for: .texcoord).first {
                let t = floats(ts)
                // SceneKit texture coordinates have v = 0 at the top; store OBJ convention (v up).
                for k in 0..<verts.count { uvs.append(k < t.count ? SIMD2(t[k].x, 1 - t[k].y) : .zero) }
                anyUV = true
            } else {
                uvs.append(contentsOf: [SIMD2<Float>](repeating: .zero, count: verts.count))
            }
            for (ei, el) in g.elements.enumerated() where el.primitiveType == .triangles {
                let m = g.materials.isEmpty ? nil : g.materials[ei % g.materials.count]
                var tex: URL?
                if let c = m?.diffuse.contents {
                    if let u = c as? URL { tex = u }
                    else if let s = c as? String { tex = URL(fileURLWithPath: s) }
                    else if let img = c as? NSImage, let tiff = img.tiffRepresentation,
                            let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                        let f = tmp.appendingPathComponent("texture_\(mats.count).png")
                        if (try? png.write(to: f)) != nil { tex = f }
                    }
                }
                mats.append(ModelData.Material(name: m?.name ?? "material_\(mats.count)", texture: tex))
                let mi = UInt16(mats.count - 1)
                let idx = indices(el)
                let nv = UInt32(verts.count)
                var k = 0
                while k + 2 < idx.count {
                    if idx[k] < nv && idx[k + 1] < nv && idx[k + 2] < nv {
                        faces.append(SIMD3(base + idx[k], base + idx[k + 1], base + idx[k + 2]))
                        faceMat.append(mi)
                    }
                    k += 3
                }
            }
        }
        guard !faces.isEmpty else { throw GModelError.noModel("No triangle mesh was found in \(url.lastPathComponent).") }
        let m = OBJReader.make(url: url, positions: pos, colors: [], uvs: anyUV ? uvs : [], faces: faces,
                               faceMaterial: mats.count > 1 ? faceMat : [], materials: mats.isEmpty ? [.init(name: "default", texture: nil)] : mats)
        return m
    }

    static func floats(_ s: SCNGeometrySource) -> [SIMD3<Float>] {
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(s.vectorCount)
        s.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let b = raw.baseAddress else { return }
            for i in 0..<s.vectorCount {
                let o = s.dataOffset + i * s.dataStride
                var v = SIMD3<Float>.zero
                for c in 0..<min(3, s.componentsPerVector) {
                    let q = o + c * s.bytesPerComponent
                    guard q + s.bytesPerComponent <= raw.count else { break }
                    if s.usesFloatComponents {
                        switch s.bytesPerComponent {
                        case 8: v[c] = Float(b.loadUnaligned(fromByteOffset: q, as: Double.self))
                        case 2: v[c] = halfToFloat(b.loadUnaligned(fromByteOffset: q, as: UInt16.self))
                        default: v[c] = b.loadUnaligned(fromByteOffset: q, as: Float.self)
                        }
                    } else {
                        v[c] = Float(b.loadUnaligned(fromByteOffset: q, as: Int16.self))
                    }
                }
                out.append(v)
            }
        }
        return out
    }

    /// IEEE half precision to Float (portable: no Float16, which Intel Macs lack).
    static func halfToFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = Int((h >> 10) & 0x1F), man = UInt32(h & 0x3FF)
        if exp == 0 { return (sign != 0 ? -1 : 1) * Float(man) * pow(2, -24) }          // zero and subnormals
        if exp == 31 { return Float(bitPattern: sign | 0x7F80_0000 | (man << 13)) }       // inf, NaN
        return Float(bitPattern: sign | (UInt32(exp - 15 + 127) << 23) | (man << 13))
    }

    static func indices(_ e: SCNGeometryElement) -> [UInt32] {
        let n = e.primitiveCount * 3
        var out = [UInt32]()
        out.reserveCapacity(n)
        e.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let b = raw.baseAddress else { return }
            for i in 0..<n {
                let o = i * e.bytesPerIndex
                guard o + e.bytesPerIndex <= raw.count else { break }
                switch e.bytesPerIndex {
                case 1: out.append(UInt32(b.load(fromByteOffset: o, as: UInt8.self)))
                case 2: out.append(UInt32(b.loadUnaligned(fromByteOffset: o, as: UInt16.self)))
                default: out.append(b.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                }
            }
        }
        return out
    }
}
