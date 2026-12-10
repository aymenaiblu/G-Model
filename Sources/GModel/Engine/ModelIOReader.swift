import Foundation
import ModelIO
import simd
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// USD / USDZ / USDA / USDC / STL / ABC meshes through Model I/O, Apple's own importer (the one Preview and Quick
/// Look use). Model I/O converts every vertex layout (half floats, interleaved or separate buffers) and index type
/// to plain Float3 positions, Float2 texture coordinates and UInt32 indices, applies each mesh's transform, and
/// reads textures packed inside USDZ files.
enum ModelIOReader {
    static let extensions: Set<String> = ["usd", "usdz", "usda", "usdc", "stl", "abc"]

    static func read(_ url: URL) throws -> ModelData {
        let asset = MDLAsset(url: url, vertexDescriptor: nil, bufferAllocator: nil)
        asset.loadTextures()
        let meshes = (asset.childObjects(of: MDLMesh.self) as? [MDLMesh]) ?? []
        guard !meshes.isEmpty else { throw GModelError.noModel("No mesh was found in \(url.lastPathComponent).") }

        var pos: [SIMD3<Double>] = []
        var uvs: [SIMD2<Float>] = []
        var faces: [SIMD3<UInt32>] = []
        var faceMat: [UInt16] = []
        var mats: [ModelData.Material] = []
        var matIndex: [ObjectIdentifier: UInt16] = [:]
        var anyUV = false
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gmodel-textures-\(UUID().uuidString)", isDirectory: true)

        for mesh in meshes {
            let n = mesh.vertexCount
            guard n > 0, let p = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3) else { continue }
            let world = MDLTransform.globalTransform(with: mesh, atTime: 0)
            let base = UInt32(pos.count)
            let pb = p.map.bytes
            for i in 0..<n {
                let q = pb + i * p.stride          // three Floats (a SIMD3<Float> load would read 16 bytes)
                let v = SIMD3<Float>(q.loadUnaligned(as: Float.self), q.loadUnaligned(fromByteOffset: 4, as: Float.self),
                                     q.loadUnaligned(fromByteOffset: 8, as: Float.self))
                let w = world * SIMD4<Float>(v.x, v.y, v.z, 1)
                pos.append(SIMD3<Double>(Double(w.x), Double(w.y), Double(w.z)))
            }
            if let t = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2) {
                let tb = t.map.bytes
                for i in 0..<n {
                    let q = tb + i * t.stride
                    uvs.append(SIMD2<Float>(q.loadUnaligned(as: Float.self), q.loadUnaligned(fromByteOffset: 4, as: Float.self)))
                }
                anyUV = true
            } else {
                uvs.append(contentsOf: [SIMD2<Float>](repeating: .zero, count: n))
            }

            for sub in (mesh.submeshes as? [MDLSubmesh]) ?? [] {
                // Material (one per distinct Model I/O material)
                var mi: UInt16 = 0
                if let m = sub.material {
                    let key = ObjectIdentifier(m)
                    if let k = matIndex[key] { mi = k } else {
                        mats.append(ModelData.Material(name: m.name.isEmpty ? "material_\(mats.count)" : m.name, texture: texture(m, asset: url, tmp: tmp, index: mats.count)))
                        mi = UInt16(mats.count - 1)
                        matIndex[key] = mi
                    }
                } else if mats.isEmpty {
                    mats.append(ModelData.Material(name: "default", texture: nil))
                }

                let ib = sub.indexBuffer(asIndexType: .uInt32)
                let count = sub.indexCount
                let map = ib.map()
                let idx = map.bytes.bindMemory(to: UInt32.self, capacity: count)
                func add(_ a: UInt32, _ b: UInt32, _ c: UInt32) {
                    guard a < UInt32(n), b < UInt32(n), c < UInt32(n), a != b, b != c, a != c else { return }
                    faces.append(SIMD3(base + a, base + b, base + c))
                    faceMat.append(mi)
                }
                switch sub.geometryType {
                case .triangles:
                    var k = 0
                    while k + 2 < count { add(idx[k], idx[k + 1], idx[k + 2]); k += 3 }
                case .triangleStrips:
                    if count >= 3 {
                        for k in 0..<(count - 2) {
                            if k % 2 == 0 { add(idx[k], idx[k + 1], idx[k + 2]) } else { add(idx[k + 1], idx[k], idx[k + 2]) }
                        }
                    }
                case .quads:
                    var k = 0
                    while k + 3 < count { add(idx[k], idx[k + 1], idx[k + 2]); add(idx[k], idx[k + 2], idx[k + 3]); k += 4 }
                case .variableTopology:
                    // Polygons with per-face vertex counts: fan-triangulate.
                    guard let topo = sub.topology, let fb = topo.faceTopology else { continue }
                    let fm = fb.map()
                    let faceCount = topo.faceCount
                    let counts = fm.bytes.bindMemory(to: UInt8.self, capacity: faceCount)
                    var k = 0
                    for f in 0..<faceCount {
                        let c = Int(counts[f])
                        if c >= 3, k + c <= count { for j in 1..<(c - 1) { add(idx[k], idx[k + j], idx[k + j + 1]) } }
                        k += c
                    }
                default:
                    continue
                }
            }
        }
        guard !faces.isEmpty else { throw GModelError.noModel("No triangles were found in \(url.lastPathComponent).") }
        if mats.isEmpty { mats = [ModelData.Material(name: "default", texture: nil)] }
        return OBJReader.make(url: url, positions: pos, colors: [], uvs: anyUV ? uvs : [], faces: faces,
                              faceMaterial: mats.count > 1 ? faceMat : [], materials: mats)
    }

    /// The base-colour texture of a material, as a file (textures inside a USDZ are written to a temporary folder).
    static func texture(_ m: MDLMaterial, asset: URL, tmp: URL, index: Int) -> URL? {
        guard let prop = m.property(with: .baseColor) ?? m.propertyNamed("diffuseColor") else { return nil }
        switch prop.type {
        case .URL:
            return prop.urlValue
        case .string:
            guard let s = prop.stringValue, !s.isEmpty else { return nil }
            let u = URL(fileURLWithPath: s, relativeTo: asset.deletingLastPathComponent())
            return FileManager.default.fileExists(atPath: u.path) ? u : nil
        case .texture:
            guard let tex = prop.textureSamplerValue?.texture, let img = tex.imageFromTexture()?.takeUnretainedValue() else { return nil }
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            let f = tmp.appendingPathComponent("texture_\(index).png")
            guard let d = CGImageDestinationCreateWithURL(f as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(d, img, nil)
            return CGImageDestinationFinalize(d) ? f : nil
        default:
            return nil
        }
    }
}
