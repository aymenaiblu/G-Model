import Foundation
import simd
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import SceneKit

/// The edited model ready to write: deleted parts removed, placement (levelling, rotation, scale) applied.
/// Coordinates are world coordinates, Z up.
struct ExportModel {
    var positions: [SIMD3<Double>]
    var colors: [SIMD3<UInt8>] = []
    var uvs: [SIMD2<Float>] = []
    var faces: [SIMD3<UInt32>] = []
    var faceMaterial: [UInt16] = []
    var materials: [ModelData.Material] = []
    var isMesh: Bool { !faces.isEmpty }

    func material(of face: Int) -> Int { faceMaterial.isEmpty ? 0 : Int(faceMaterial[face]) }

    /// Keeps the given vertices and faces (faces index the original vertex array).
    func subset(vertices keep: [Int], faces newFaces: [SIMD3<UInt32>], sourceFaces: [Int]) -> ExportModel {
        var m = ExportModel(positions: keep.map { positions[$0] })
        if !colors.isEmpty { m.colors = keep.map { colors[$0] } }
        if !uvs.isEmpty { m.uvs = keep.map { uvs[$0] } }
        m.faces = newFaces
        if !faceMaterial.isEmpty { m.faceMaterial = sourceFaces.map { faceMaterial[$0] } }
        m.materials = materials
        return m
    }

    /// Every n-th point (clouds), keeping colours.
    func strided(maxPoints: Int) -> ExportModel {
        guard positions.count > maxPoints, maxPoints > 0 else { return self }
        let step = Double(positions.count) / Double(maxPoints)
        let idx = (0..<maxPoints).map { Int(Double($0) * step) }
        var m = ExportModel(positions: idx.map { positions[$0] })
        if !colors.isEmpty { m.colors = idx.map { colors[$0] } }
        return m
    }

    func transformed(_ f: (SIMD3<Double>) -> SIMD3<Double>) -> ExportModel {
        var m = self
        m.positions = positions.map(f)
        return m
    }

    func bounds() -> (SIMD3<Double>, SIMD3<Double>) {
        guard var lo = positions.first else { return (.zero, .zero) }
        var hi = lo
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (lo, hi)
    }

    func vertexNormals() -> [SIMD3<Double>] {
        var n = [SIMD3<Double>](repeating: .zero, count: positions.count)
        let count = positions.count
        for f in faces where Int(f.x) < count && Int(f.y) < count && Int(f.z) < count {
            let a = positions[Int(f.x)], b = positions[Int(f.y)], c = positions[Int(f.z)]
            let fn = simd_cross(b - a, c - a)
            n[Int(f.x)] += fn; n[Int(f.y)] += fn; n[Int(f.z)] += fn
        }
        return n.map { let l = simd_length($0); return l > 0 ? $0 / l : SIMD3(0, 0, 1) }
    }

    var surfaceArea: Double {
        faces.reduce(0) { acc, f in
            acc + simd_length(simd_cross(positions[Int(f.y)] - positions[Int(f.x)], positions[Int(f.z)] - positions[Int(f.x)])) / 2
        }
    }
}

/// File writers. Each was first written and checked in Python (validation/exporters): GLB validated with
/// pygltflib and trimesh (round trip 1e-7), STL watertight in trimesh, DXF read by ezdxf, E57 read exactly by pye57.
enum Exporters {
    static let generator = "\(AppInfo.name) — \(AppInfo.credit)"

    // MARK: Textures

    static func loadImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// JPEG bytes of an image scaled so its longer side is at most `maxSide`.
    static func jpeg(_ img: CGImage, maxSide: Int, quality: Double) -> Data? {
        let scale = min(1, Double(maxSide) / Double(max(img.width, img.height)))
        let w = max(1, Int((Double(img.width) * scale).rounded())), h = max(1, Int((Double(img.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let scaled = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: GLB

    private struct GLB {
        var bin = Data()
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []

        mutating func view(_ d: Data, target: Int?) -> Int {
            let off = bin.count
            bin.append(d)
            while bin.count % 4 != 0 { bin.append(0) }
            var v: [String: Any] = ["buffer": 0, "byteOffset": off, "byteLength": d.count]
            if let target { v["target"] = target }
            views.append(v)
            return views.count - 1
        }

        mutating func accessor(_ view: Int, componentType: Int, count: Int, type: String,
                               normalized: Bool = false, min: [Double]? = nil, max: [Double]? = nil) -> Int {
            var a: [String: Any] = ["bufferView": view, "componentType": componentType, "count": count, "type": type]
            if normalized { a["normalized"] = true }
            if let min { a["min"] = min }
            if let max { a["max"] = max }
            accessors.append(a)
            return accessors.count - 1
        }

        func write(json: [String: Any], to url: URL) throws {
            var j = json
            j["accessors"] = accessors
            j["bufferViews"] = views
            j["buffers"] = [["byteLength": bin.count]]
            var js = try JSONSerialization.data(withJSONObject: j, options: [.sortedKeys])
            while js.count % 4 != 0 { js.append(0x20) }
            var out = Data()
            func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
            out.append(contentsOf: Array("glTF".utf8)); u32(2); u32(12 + 8 + js.count + 8 + bin.count)
            u32(js.count); out.append(contentsOf: Array("JSON".utf8)); out.append(js)
            u32(bin.count); out.append(contentsOf: [0x42, 0x49, 0x4E, 0x00]); out.append(bin)
            try out.write(to: url)
        }
    }

    static func floatData<T>(_ a: [T]) -> Data { a.withUnsafeBytes { Data($0) } }

    /// Z-up world → glTF Y-up: (x, y, z) → (x, z, −y).
    static func yUp(_ p: SIMD3<Double>) -> SIMD3<Float> { SIMD3(Float(p.x), Float(p.z), Float(-p.y)) }

    /// Textured mesh as a single binary glTF. `jpegs[i]` is the texture of material i (nil = untextured).
    static func writeGLB(mesh m: ExportModel, jpegs: [Data?], extras: [String: Any], to url: URL) throws {
        var g = GLB()
        let P = m.positions.map(yUp)
        let N = m.vertexNormals().map { SIMD3<Float>(Float($0.x), Float($0.z), Float(-$0.y)) }
        var lo = P.first ?? .zero, hi = lo
        for p in P { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        // Tightly packed VEC3 floats (SIMD3<Float> has 16-byte stride, so flatten).
        let flatP = P.flatMap { [$0.x, $0.y, $0.z] }, flatN = N.flatMap { [$0.x, $0.y, $0.z] }
        let aP = g.accessor(g.view(floatData(flatP), target: 34962), componentType: 5126, count: P.count, type: "VEC3",
                            min: [Double(lo.x), Double(lo.y), Double(lo.z)], max: [Double(hi.x), Double(hi.y), Double(hi.z)])
        let aN = g.accessor(g.view(floatData(flatN), target: 34962), componentType: 5126, count: N.count, type: "VEC3")
        var attrs: [String: Any] = ["POSITION": aP, "NORMAL": aN]
        let textured = !m.uvs.isEmpty && jpegs.contains { $0 != nil }
        if textured {
            let flatT = m.uvs.flatMap { [$0.x, 1 - $0.y] }
            attrs["TEXCOORD_0"] = g.accessor(g.view(floatData(flatT), target: 34962), componentType: 5126, count: m.uvs.count, type: "VEC2")
        }
        if !m.colors.isEmpty && !textured {
            let flatC = m.colors.flatMap { c -> [UInt8] in [c.x, c.y, c.z, 255] }
            attrs["COLOR_0"] = g.accessor(g.view(Data(flatC), target: 34962), componentType: 5121, count: m.colors.count,
                                          type: "VEC4", normalized: true)
        }
        // One primitive per material.
        let matCount = max(1, m.materials.count)
        var byMat = [[UInt32]](repeating: [], count: matCount)
        for (fi, f) in m.faces.enumerated() {
            let k = min(matCount - 1, m.material(of: fi))
            byMat[k] += [f.x, f.y, f.z]
        }
        var primitives: [[String: Any]] = []
        var materials: [[String: Any]] = []
        var images: [[String: Any]] = []
        var textures: [[String: Any]] = []
        for k in 0..<matCount where !byMat[k].isEmpty {
            let ai = g.accessor(g.view(floatData(byMat[k]), target: 34963), componentType: 5125, count: byMat[k].count, type: "SCALAR")
            var pbr: [String: Any] = ["baseColorFactor": [1, 1, 1, 1], "metallicFactor": 0.0, "roughnessFactor": 1.0]
            if textured, k < jpegs.count, let jp = jpegs[k] {
                let iv = g.view(jp, target: nil)
                images.append(["bufferView": iv, "mimeType": "image/jpeg"])
                textures.append(["source": images.count - 1, "sampler": 0])
                pbr["baseColorTexture"] = ["index": textures.count - 1]
            }
            materials.append(["name": k < m.materials.count ? m.materials[k].name : "material", "pbrMetallicRoughness": pbr, "doubleSided": true])
            primitives.append(["attributes": attrs, "indices": ai, "material": materials.count - 1, "mode": 4])
        }
        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": generator, "copyright": "Developed by Aymen Aiblu", "extras": extras],
            "scene": 0, "scenes": [["nodes": [0]]], "nodes": [["mesh": 0, "name": "model"]],
            "meshes": [["name": "model", "primitives": primitives]], "materials": materials]
        if !images.isEmpty {
            json["images"] = images
            json["textures"] = textures
            json["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        }
        try g.write(json: json, to: url)
    }

    /// Coloured point cloud as glTF points (mode 0).
    static func writeGLBPoints(_ m: ExportModel, extras: [String: Any], to url: URL) throws {
        var g = GLB()
        let P = m.positions.map(yUp)
        var lo = P.first ?? .zero, hi = lo
        for p in P { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let flatP = P.flatMap { [$0.x, $0.y, $0.z] }
        var attrs: [String: Any] = ["POSITION": g.accessor(g.view(floatData(flatP), target: 34962), componentType: 5126, count: P.count,
                                                             type: "VEC3", min: [Double(lo.x), Double(lo.y), Double(lo.z)],
                                                             max: [Double(hi.x), Double(hi.y), Double(hi.z)])]
        if !m.colors.isEmpty {
            let flatC = m.colors.flatMap { c -> [UInt8] in [c.x, c.y, c.z, 255] }
            attrs["COLOR_0"] = g.accessor(g.view(Data(flatC), target: 34962), componentType: 5121, count: m.colors.count, type: "VEC4", normalized: true)
        }
        let json: [String: Any] = [
            "asset": ["version": "2.0", "generator": generator, "copyright": "Developed by Aymen Aiblu", "extras": extras],
            "scene": 0, "scenes": [["nodes": [0]]], "nodes": [["mesh": 0, "name": "point cloud"]],
            "meshes": [["name": "point cloud", "primitives": [["attributes": attrs, "mode": 0, "material": 0]]]],
            "materials": [["name": "points", "pbrMetallicRoughness": ["baseColorFactor": [1, 1, 1, 1], "metallicFactor": 0.0, "roughnessFactor": 1.0], "extensions": ["KHR_materials_unlit": [String: Any]()]]],
            "extensionsUsed": ["KHR_materials_unlit"]]
        try g.write(json: json, to: url)
    }

    /// Web GLB within a size budget: textures to JPEG (4096 px, then 2048, then 1024), and quadric
    /// simplification only when the geometry alone would not fit. Returns a description of what was done.
    static func writeWebGLB(_ m0: ExportModel, budgetMB: Double, maxTexture: Int, extras: [String: Any], to url: URL,
                            progress: @escaping (String) -> Void) throws -> String {
        let budget = budgetMB * 1_000_000
        var notes: [String] = []
        if !m0.isMesh {
            let maxPts = Int(budget * 0.97 / 16)
            let m = m0.strided(maxPoints: maxPts)
            if m.positions.count < m0.positions.count { notes.append("subsampled to \(m.positions.count.formatted()) of \(m0.positions.count.formatted()) points") }
            try writeGLBPoints(m, extras: extras, to: url)
            return notes.joined(separator: "; ")
        }
        let images: [CGImage?] = m0.materials.map { $0.texture.flatMap(loadImage) }
        func encode(_ side: Int, _ q: Double) -> [Data?] { images.map { $0.flatMap { jpeg($0, maxSide: side, quality: q) } } }
        func geomBytes(_ m: ExportModel) -> Double {
            Double(m.positions.count) * (24 + (m.uvs.isEmpty ? 0 : 8)) + Double(m.faces.count) * 12 + 4096
        }
        var side = maxTexture
        progress("Compressing textures (\(side) px)…")
        var jp = encode(side, 0.85)
        var texBytes = Double(jp.compactMap { $0?.count }.reduce(0, +))
        while geomBytes(m0) + texBytes > budget && side > 2048 {
            side /= 2
            progress("Compressing textures (\(side) px)…")
            jp = encode(side, 0.82)
            texBytes = Double(jp.compactMap { $0?.count }.reduce(0, +))
        }
        var m = m0
        if geomBytes(m) + texBytes > budget {
            let room = max(budget * 0.25, budget - texBytes) * 0.92
            let target = max(20_000, Int(Double(m.faces.count) * room / geomBytes(m)))
            if target < m.faces.count {
                progress("Simplifying \(m.faces.count.formatted()) faces to about \(target.formatted())…")
                let r = MeshSimplifier.simplify(positions: m.positions, faces: m.faces, targetFaces: target)
                m = m.subset(vertices: r.keptVertices, faces: r.faces, sourceFaces: r.sourceFace)
                notes.append("simplified from \(m0.faces.count.formatted()) to \(m.faces.count.formatted()) faces (quadric error, texture seams kept)")
            }
        }
        while geomBytes(m) + texBytes > budget && side > 1024 {
            side /= 2
            progress("Compressing textures (\(side) px)…")
            jp = encode(side, 0.8)
            texBytes = Double(jp.compactMap { $0?.count }.reduce(0, +))
        }
        if texBytes > 0 { notes.insert("textures \(side) px JPEG", at: 0) }
        progress("Writing GLB…")
        try writeGLB(mesh: m, jpegs: jp, extras: extras, to: url)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        notes.append(String(format: "%.1f MB", Double(size) / 1_000_000))
        if Double(size) > budget { notes.append("still above the \(Int(budgetMB)) MB target: crop the model or lower the texture size") }
        return notes.joined(separator: "; ")
    }

    // MARK: OBJ (Y-up, for Blender and most 3D tools)

    static func writeOBJ(_ m: ExportModel, to url: URL, yUpAxes: Bool = true) throws {
        let fm = FileManager.default
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        let texDir = dir.appendingPathComponent("\(base)_textures", isDirectory: true)
        var mtl = "# \(generator)\n"
        for (i, mat) in m.materials.enumerated() {
            let name = "material_\(i)"
            mtl += "newmtl \(name)\nKa 1 1 1\nKd 1 1 1\nKs 0 0 0\nd 1\nillum 1\n"
            if let t = mat.texture, fm.fileExists(atPath: t.path) {
                try fm.createDirectory(at: texDir, withIntermediateDirectories: true)
                let dst = texDir.appendingPathComponent("\(name).\(t.pathExtension.lowercased())")
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: t, to: dst)
                mtl += "map_Kd \(base)_textures/\(dst.lastPathComponent)\n"
            }
            mtl += "\n"
        }
        if m.isMesh { try mtl.write(to: dir.appendingPathComponent("\(base).mtl"), atomically: true, encoding: .utf8) }
        fm.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        var buf = "# \(generator)\n# Y up (Blender: import with Forward -Z, Up Y, the default)\n"
        if m.isMesh { buf += "mtllib \(base).mtl\n" }
        func flush(_ force: Bool = false) { if force || buf.utf8.count > 4_000_000 { h.write(Data(buf.utf8)); buf = "" } }
        let hasColor = !m.colors.isEmpty && m.uvs.isEmpty
        for (i, p) in m.positions.enumerated() {
            let q = yUpAxes ? SIMD3(p.x, p.z, -p.y) : p
            if hasColor {
                let c = m.colors[i]
                buf += String(format: "v %.6f %.6f %.6f %.4f %.4f %.4f\n", q.x, q.y, q.z, Double(c.x) / 255, Double(c.y) / 255, Double(c.z) / 255)
            } else {
                buf += String(format: "v %.6f %.6f %.6f\n", q.x, q.y, q.z)
            }
            flush()
        }
        for t in m.uvs { buf += String(format: "vt %.6f %.6f\n", t.x, t.y); flush() }
        var current = -1
        let uv = !m.uvs.isEmpty
        for (fi, f) in m.faces.enumerated() {
            let k = m.material(of: fi)
            if k != current { buf += "usemtl material_\(k)\n"; current = k }
            let a = f.x + 1, b = f.y + 1, c = f.z + 1
            buf += uv ? "f \(a)/\(a) \(b)/\(b) \(c)/\(c)\n" : "f \(a) \(b) \(c)\n"
            flush()
        }
        flush(true)
    }

    // MARK: PLY (Z-up, binary)

    static func writePLY(_ m: ExportModel, to url: URL, double: Bool) throws {
        let color = !m.colors.isEmpty
        let t = double ? "double" : "float"
        var header = "ply\nformat binary_little_endian 1.0\ncomment \(generator)\nelement vertex \(m.positions.count)\n"
        header += "property \(t) x\nproperty \(t) y\nproperty \(t) z\n"
        if color { header += "property uchar red\nproperty uchar green\nproperty uchar blue\n" }
        if m.isMesh { header += "element face \(m.faces.count)\nproperty list uchar int vertex_indices\n" }
        header += "end_header\n"
        var d = Data(header.utf8)
        d.reserveCapacity(d.count + m.positions.count * (double ? 27 : 15) + m.faces.count * 13)
        for (i, p) in m.positions.enumerated() {
            if double {
                let v = [p.x, p.y, p.z]
                v.withUnsafeBytes { d.append(contentsOf: $0) }
            } else {
                let v = [Float(p.x), Float(p.y), Float(p.z)]
                v.withUnsafeBytes { d.append(contentsOf: $0) }
            }
            if color { let c = m.colors[i]; d.append(contentsOf: [c.x, c.y, c.z]) }
        }
        for f in m.faces {
            d.append(3)
            let v = [Int32(f.x), Int32(f.y), Int32(f.z)]
            v.withUnsafeBytes { d.append(contentsOf: $0) }
        }
        try d.write(to: url)
    }

    // MARK: STL (binary, ArchiCAD and 3D printing)

    static func writeSTL(_ m: ExportModel, to url: URL) throws {
        var d = Data()
        var hdr = Array("\(AppInfo.name) binary STL - \(AppInfo.credit)".utf8)
        hdr += [UInt8](repeating: 0x20, count: max(0, 80 - hdr.count))
        d.append(contentsOf: hdr.prefix(80))
        var n = UInt32(m.faces.count).littleEndian
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        d.reserveCapacity(84 + m.faces.count * 50)
        for f in m.faces {
            let a = m.positions[Int(f.x)], b = m.positions[Int(f.y)], c = m.positions[Int(f.z)]
            var nn = simd_cross(b - a, c - a)
            let l = simd_length(nn)
            if l > 0 { nn /= l }
            let v: [Float] = [nn, a, b, c].flatMap { [Float($0.x), Float($0.y), Float($0.z)] }
            v.withUnsafeBytes { d.append(contentsOf: $0) }
            d.append(contentsOf: [0, 0])
        }
        try d.write(to: url)
    }

    // MARK: XYZ (ASCII, ArchiCAD point clouds)

    static func writeXYZ(_ m: ExportModel, to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        var buf = ""
        let color = !m.colors.isEmpty
        for (i, p) in m.positions.enumerated() {
            if color {
                let c = m.colors[i]
                buf += String(format: "%.4f %.4f %.4f %d %d %d\n", p.x, p.y, p.z, Int(c.x), Int(c.y), Int(c.z))
            } else {
                buf += String(format: "%.4f %.4f %.4f\n", p.x, p.y, p.z)
            }
            if buf.utf8.count > 4_000_000 { h.write(Data(buf.utf8)); buf = "" }
        }
        h.write(Data(buf.utf8))
    }

    // MARK: DXF (R12: 3DFACE mesh, POINT cloud, measurement lines and labels)

    static func writeDXF(_ m: ExportModel, measurements: [(name: String, points: [SIMD3<Double>], closed: Bool, label: String)],
                         maxPoints: Int = 2_000_000, to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        var buf = ["0", "SECTION", "2", "HEADER", "9", "$ACADVER", "1", "AC1009", "9", "$INSUNITS", "70", "6", "0", "ENDSEC",
                   "0", "SECTION", "2", "TABLES", "0", "TABLE", "2", "LAYER", "70", "3",
                   "0", "LAYER", "2", "MESH", "70", "0", "62", "8", "6", "CONTINUOUS",
                   "0", "LAYER", "2", "POINTS", "70", "0", "62", "8", "6", "CONTINUOUS",
                   "0", "LAYER", "2", "MEASUREMENTS", "70", "0", "62", "1", "6", "CONTINUOUS",
                   "0", "ENDTAB", "0", "ENDSEC", "0", "SECTION", "2", "ENTITIES"].joined(separator: "\n") + "\n"
        func f(_ v: Double) -> String { String(format: "%.5f", v) }
        func flush(_ force: Bool = false) { if force || buf.utf8.count > 4_000_000 { h.write(Data(buf.utf8)); buf = "" } }
        if m.isMesh {
            for fc in m.faces {
                let a = m.positions[Int(fc.x)], b = m.positions[Int(fc.y)], c = m.positions[Int(fc.z)]
                buf += "0\n3DFACE\n8\nMESH\n"
                for (k, p) in [a, b, c, c].enumerated() {
                    buf += "\(10 + k)\n\(f(p.x))\n\(20 + k)\n\(f(p.y))\n\(30 + k)\n\(f(p.z))\n"
                }
                flush()
            }
        } else {
            let s = m.strided(maxPoints: maxPoints)
            for p in s.positions {
                buf += "0\nPOINT\n8\nPOINTS\n10\n\(f(p.x))\n20\n\(f(p.y))\n30\n\(f(p.z))\n"
                flush()
            }
        }
        // Measurements: 3D polylines with a label at the first point.
        let ext: Double = {
            let (lo, hi) = m.bounds()
            return max(simd_length(hi - lo), 1e-6)
        }()
        for ms in measurements where !ms.points.isEmpty {
            if ms.points.count >= 2 {
                buf += "0\nPOLYLINE\n8\nMEASUREMENTS\n66\n1\n70\n\(ms.closed ? 9 : 8)\n10\n0\n20\n0\n30\n0\n"
                for p in ms.points { buf += "0\nVERTEX\n8\nMEASUREMENTS\n10\n\(f(p.x))\n20\n\(f(p.y))\n30\n\(f(p.z))\n70\n32\n" }
                buf += "0\nSEQEND\n8\nMEASUREMENTS\n"
            } else {
                let p = ms.points[0]
                buf += "0\nPOINT\n8\nMEASUREMENTS\n10\n\(f(p.x))\n20\n\(f(p.y))\n30\n\(f(p.z))\n"
            }
            let p = ms.points[0]
            let text = (ms.name + ": " + ms.label).replacingOccurrences(of: "\n", with: " ")
            buf += "0\nTEXT\n8\nMEASUREMENTS\n10\n\(f(p.x))\n20\n\(f(p.y))\n30\n\(f(p.z))\n40\n\(f(ext * 0.01))\n1\n\(text)\n"
        }
        buf += "0\nENDSEC\n0\nEOF\n"
        flush(true)
    }

    // MARK: E57 (ASTM E2807; ArchiCAD, Revit, ReCap, CloudCompare)

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x82F63B78 : c >> 1 }
        return c
    }

    static func crc32c(_ d: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for b in d { crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFFFFFF
    }

    /// Paged writer: every 1,020 logical bytes become a 1,024-byte physical page ending in a big-endian CRC-32C.
    private final class PagedWriter {
        let h: FileHandle
        var pending = Data()
        var logical = 0
        var firstPage: Data?
        init(_ h: FileHandle) { self.h = h }
        func append(_ d: Data) {
            pending.append(d)
            logical += d.count
            while pending.count >= 1020 { emit(pending.prefix(1020)); pending.removeFirst(1020) }
        }
        func emit(_ page: Data) {
            let p = Data(page)
            if firstPage == nil { firstPage = p }
            var c = Exporters.crc32c(p).bigEndian
            h.write(p)
            h.write(withUnsafeBytes(of: &c) { Data($0) })
        }
        func finish() {
            if !pending.isEmpty {
                pending.append(Data(count: 1020 - pending.count))
                emit(pending)
                pending = Data()
            }
        }
        static func phys(_ l: Int) -> Int { (l / 1020) * 1024 + l % 1020 }
    }

    static func writeE57(_ m: ExportModel, name: String, to url: URL) throws {
        let n = m.positions.count
        let color = !m.colors.isEmpty
        let widths = color ? [8, 8, 8, 1, 1, 1] : [8, 8, 8]
        let recPerPacket = max(4, (65536 - 64) / (widths.reduce(0, +) + 1) / 4 * 4 - 8)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        let w = PagedWriter(h)
        w.append(Data(count: 48))                    // file header (patched at the end)
        let secLogical = w.logical
        w.append(Data(count: 32))                    // compressed-vector section header (patched)
        let dataLogical = w.logical
        var s = 0
        while s < n {
            let e = min(n, s + recPerPacket)
            var bufs: [Data] = []
            for k in 0..<3 {
                let v = (s..<e).map { m.positions[$0][k] }
                bufs.append(v.withUnsafeBytes { Data($0) })
            }
            if color { for k in 0..<3 { bufs.append(Data((s..<e).map { m.colors[$0][k] })) } }
            let hdrLen = 6 + 2 * bufs.count
            let body = bufs.reduce(0) { $0 + $1.count }
            let plen = hdrLen + body
            let padded = plen + (4 - plen % 4) % 4
            var pkt = Data([1, 0])
            var l16 = UInt16(padded - 1).littleEndian, c16 = UInt16(bufs.count).littleEndian
            withUnsafeBytes(of: &l16) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: &c16) { pkt.append(contentsOf: $0) }
            for b in bufs { var bl = UInt16(b.count).littleEndian; withUnsafeBytes(of: &bl) { pkt.append(contentsOf: $0) } }
            for b in bufs { pkt.append(b) }
            pkt.append(Data(count: padded - plen))
            w.append(pkt)
            s = e
        }
        let secLen = w.logical - secLogical
        let (lo, hi) = m.bounds()
        func g() -> String { "{" + UUID().uuidString + "}" }
        var proto = "<cartesianX type=\"Float\"/><cartesianY type=\"Float\"/><cartesianZ type=\"Float\"/>"
        var limits = ""
        if color {
            proto += ["Red", "Green", "Blue"].map { "<color\($0) type=\"Integer\" minimum=\"0\" maximum=\"255\"/>" }.joined()
            limits = "<colorLimits type=\"Structure\">" + ["Red", "Green", "Blue"].map {
                "<color\($0)Minimum type=\"Integer\">0</color\($0)Minimum><color\($0)Maximum type=\"Integer\">255</color\($0)Maximum>"
            }.joined() + "</colorLimits>"
        }
        let gps = Date().timeIntervalSince1970 - 315964800 + 18
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<e57Root type=\"Structure\" xmlns=\"http://www.astm.org/COMMIT/E57/2010-e57-v1.0\">"
            + "<formatName type=\"String\"><![CDATA[ASTM E57 3D Imaging Data File]]></formatName>"
            + "<guid type=\"String\"><![CDATA[\(g())]]></guid>"
            + "<versionMajor type=\"Integer\">1</versionMajor><versionMinor type=\"Integer\">0</versionMinor>"
            + "<e57LibraryVersion type=\"String\"><![CDATA[\(generator)]]></e57LibraryVersion>"
            + "<creationDateTime type=\"Structure\"><dateTimeValue type=\"Float\">\(String(format: "%.3f", gps))</dateTimeValue>"
            + "<isAtomicClockReferenced type=\"Integer\">0</isAtomicClockReferenced></creationDateTime>"
            + "<data3D type=\"Vector\" allowHeterogeneousChildren=\"1\"><vectorChild type=\"Structure\">"
            + "<guid type=\"String\"><![CDATA[\(g())]]></guid><name type=\"String\"><![CDATA[\(name)]]></name>"
            + "<points type=\"CompressedVector\" fileOffset=\"\(PagedWriter.phys(secLogical))\" recordCount=\"\(n)\">"
            + "<prototype type=\"Structure\">\(proto)</prototype><codecs type=\"Vector\" allowHeterogeneousChildren=\"1\"></codecs></points>"
            + "<cartesianBounds type=\"Structure\"><xMinimum type=\"Float\">\(lo.x)</xMinimum><xMaximum type=\"Float\">\(hi.x)</xMaximum>"
            + "<yMinimum type=\"Float\">\(lo.y)</yMinimum><yMaximum type=\"Float\">\(hi.y)</yMaximum>"
            + "<zMinimum type=\"Float\">\(lo.z)</zMinimum><zMaximum type=\"Float\">\(hi.z)</zMaximum></cartesianBounds>"
            + "\(limits)</vectorChild></data3D><images2D type=\"Vector\" allowHeterogeneousChildren=\"1\"></images2D></e57Root>"
        let xmlData = Data(xml.utf8)
        let xmlLogical = w.logical
        w.append(xmlData)
        w.finish()
        let physLen = (w.logical + 1019) / 1020 * 1024
        // Patch page 0: file header and section header.
        guard var page0 = w.firstPage else { return }
        func put64(_ v: Int, at o: Int) { var x = UInt64(v).littleEndian; withUnsafeBytes(of: &x) { page0.replaceSubrange(o..<o + 8, with: $0) } }
        func put32(_ v: Int, at o: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { page0.replaceSubrange(o..<o + 4, with: $0) } }
        page0.replaceSubrange(0..<8, with: Array("ASTM-E57".utf8))
        put32(1, at: 8); put32(0, at: 12)
        put64(physLen, at: 16); put64(PagedWriter.phys(xmlLogical), at: 24); put64(xmlData.count, at: 32); put64(1024, at: 40)
        page0[secLogical] = 1
        for k in 1..<8 { page0[secLogical + k] = 0 }
        put64(secLen, at: secLogical + 8); put64(PagedWriter.phys(dataLogical), at: secLogical + 16); put64(0, at: secLogical + 24)
        try h.seek(toOffset: 0)
        var c = crc32c(page0).bigEndian
        h.write(page0)
        h.write(withUnsafeBytes(of: &c) { Data($0) })
    }

    // MARK: USDZ (Blender, Apple Quick Look, Reality Composer)

    static func writeUSDZ(_ m: ExportModel, to url: URL) throws {
        let scene = SCNScene()
        let P = m.positions.map(yUp)
        let vs = SCNGeometrySource(vertices: P.map { SCNVector3($0.x, $0.y, $0.z) })
        let N = m.vertexNormals().map { SCNVector3(Float($0.x), Float($0.z), Float(-$0.y)) }
        var sources = [vs, SCNGeometrySource(normals: N)]
        if !m.uvs.isEmpty { sources.append(SCNGeometrySource(textureCoordinates: m.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat(1 - $0.y)) })) }
        let matCount = max(1, m.materials.count)
        var byMat = [[UInt32]](repeating: [], count: matCount)
        for (fi, f) in m.faces.enumerated() { byMat[min(matCount - 1, m.material(of: fi))] += [f.x, f.y, f.z] }
        var elements: [SCNGeometryElement] = []
        var mats: [SCNMaterial] = []
        for k in 0..<matCount where !byMat[k].isEmpty {
            elements.append(SCNGeometryElement(indices: byMat[k], primitiveType: .triangles))
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            mat.isDoubleSided = true
            if k < m.materials.count, let t = m.materials[k].texture { mat.diffuse.contents = t }
            mats.append(mat)
        }
        let geo = SCNGeometry(sources: sources, elements: elements)
        geo.materials = mats
        scene.rootNode.addChildNode(SCNNode(geometry: geo))
        guard scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) else {
            throw GModelError.unsupported("macOS could not write the USDZ file. Use GLB or OBJ instead.")
        }
    }

    // MARK: Georeference side files

    static func cesiumSnippet(glbName: String, geo: Georeference) -> String {
        let m = geo.worldToENU.rowMajor4x4.map { String(format: "%.10g", $0) }.joined(separator: ", ")
        return """
        <!-- CesiumJS: place \(glbName) on the globe. Generated by \(generator). -->
        <script>
          // Heights are ellipsoidal (WGS84). Add the local geoid height if your heights are above sea level.
          const origin = Cesium.Cartesian3.fromDegrees(\(String(format: "%.9f", geo.origin.lon)), \(String(format: "%.9f", geo.origin.lat)), \(String(format: "%.3f", geo.origin.h)));
          const enu = Cesium.Transforms.eastNorthUpToFixedFrame(origin);
          // Model (Z-up metres) to local east-north-up: scale, rotation and offset fitted in G-Model.
          const modelToENU = Cesium.Matrix4.fromRowMajorArray([\(m)]);
          const modelMatrix = Cesium.Matrix4.multiply(enu, modelToENU, new Cesium.Matrix4());
          Cesium.Model.fromGltfAsync({ url: "\(glbName)", modelMatrix: modelMatrix }).then(function (model) {
            viewer.scene.primitives.add(model);
            viewer.camera.flyToBoundingSphere(new Cesium.BoundingSphere(origin, 60));
          });
        </script>
        """
    }

    static func kml(name: String, geo: Georeference) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
          <Document>
            <name>\(name)</name>
            <description>Georeference of \(name), \(generator). Method: \(geo.method.rawValue).</description>
            <Placemark>
              <name>\(name) — model origin</name>
              <Point><altitudeMode>absolute</altitudeMode><coordinates>\(String(format: "%.9f,%.9f,%.3f", geo.origin.lon, geo.origin.lat, geo.origin.h))</coordinates></Point>
            </Placemark>
          </Document>
        </kml>
        """
    }

    static func georeferenceJSON(_ geo: Georeference, name: String) -> Data {
        let u = Geo.utm(lat: geo.origin.lat, lon: geo.origin.lon)
        var obj: [String: Any] = [
            "generator": generator,
            "model": name,
            "method": geo.method.rawValue,
            "origin_wgs84": ["latitude": geo.origin.lat, "longitude": geo.origin.lon, "height_m": geo.origin.h],
            "origin_utm": ["zone": u.label, "easting": u.easting, "northing": u.northing],
            "heading_deg_clockwise_from_north_of_model_plus_Y": geo.headingDegrees,
            "model_to_local_ENU": ["scale": geo.worldToENU.s, "rotation_row_major": geo.worldToENU.r,
                                   "translation_m": geo.worldToENU.t, "matrix4_row_major": geo.worldToENU.rowMajor4x4],
            "note": "ENU = east, north, up in metres at the origin. Model coordinates are Z up."]
        if let r = geo.rms { obj["control_point_rms_m"] = r }
        if !geo.controlPoints.isEmpty {
            obj["control_points"] = geo.controlPoints.map { c -> [String: Any] in
                var d: [String: Any] = ["name": c.name, "used": c.use]
                if let p = c.model { d["model_xyz"] = p }
                if let la = c.lat { d["latitude"] = la }
                if let lo = c.lon { d["longitude"] = lo }
                if let hh = c.h { d["height_m"] = hh }
                if let r = c.residual { d["residual_m"] = r }
                return d
            }
        }
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}
