import Foundation
import simd

/// A coloured point cloud held in memory.
struct PointCloud {
    var positions: [SIMD3<Float>]
    var colors: [SIMD3<UInt8>]      // empty when the source had no colour
    var sourceCount: Int            // points in the file before any subsampling

    var count: Int { positions.count }
    var hasColor: Bool { colors.count == positions.count && !colors.isEmpty }

    func bounds() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = positions.first else { return (.zero, .zero) }
        var hi = lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }
}

enum PLYError: LocalizedError {
    case notPLY, badHeader(String), unsupported(String), truncated
    var errorDescription: String? {
        switch self {
        case .notPLY: return "Not a PLY file."
        case .badHeader(let s): return "Unreadable PLY header: \(s)"
        case .unsupported(let s): return "Unsupported PLY content: \(s)"
        case .truncated: return "The PLY file ends early."
        }
    }
}

/// PLY reader for point clouds: ASCII, binary little- and big-endian; any scalar types;
/// list properties inside the vertex element (as OpenMVS writes) are skipped correctly.
enum PLY {
    private struct Prop {
        var name: String
        var type: String
        var isList: Bool
        var countType: String
    }

    static func size(_ t: String) -> Int? {
        switch t {
        case "char", "int8", "uchar", "uint8": return 1
        case "short", "int16", "ushort", "uint16": return 2
        case "int", "int32", "uint", "uint32", "float", "float32": return 4
        case "double", "float64": return 8
        default: return nil
        }
    }

    /// Reads at most `maxPoints` points (evenly subsampled) when set.
    static func read(_ url: URL, maxPoints: Int? = nil) throws -> PointCloud {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> PointCloud in
            guard let base = raw.baseAddress, raw.count > 10 else { throw PLYError.notPLY }
            // Header
            guard let endRange = data.range(of: Data("end_header".utf8)) else { throw PLYError.notPLY }
            var bodyStart = endRange.upperBound
            while bodyStart < data.count && (raw[bodyStart] == 0x0D || raw[bodyStart] == 0x0A) {
                bodyStart += 1
                if raw[bodyStart - 1] == 0x0A { break }
            }
            guard let header = String(data: data[data.startIndex..<endRange.lowerBound], encoding: .ascii),
                  header.hasPrefix("ply") else { throw PLYError.notPLY }
            var format = ""
            var vertexCount = 0
            var props: [Prop] = []
            var inVertex = false
            var vertexIsFirst = true
            var sawElement = false
            for line in header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                let t = line.split(separator: " ").map(String.init)
                guard let k = t.first else { continue }
                if k == "format", t.count >= 2 { format = t[1] }
                else if k == "element", t.count >= 3 {
                    inVertex = t[1] == "vertex"
                    if inVertex {
                        vertexCount = Int(t[2]) ?? 0
                        if sawElement { vertexIsFirst = false }
                    }
                    sawElement = true
                } else if k == "property", inVertex {
                    if t.count >= 5, t[1] == "list" {
                        props.append(Prop(name: t[4], type: t[3], isList: true, countType: t[2]))
                    } else if t.count >= 3 {
                        props.append(Prop(name: t[2], type: t[1], isList: false, countType: ""))
                    }
                }
            }
            guard vertexCount > 0 else { throw PLYError.badHeader("no vertices") }
            guard vertexIsFirst else { throw PLYError.unsupported("vertex element is not first") }
            guard let ix = props.firstIndex(where: { $0.name == "x" }),
                  let iy = props.firstIndex(where: { $0.name == "y" }),
                  let iz = props.firstIndex(where: { $0.name == "z" }) else { throw PLYError.badHeader("no x/y/z") }
            let ir = props.firstIndex(where: { $0.name == "red" || $0.name == "diffuse_red" || $0.name == "r" })
            let ig = props.firstIndex(where: { $0.name == "green" || $0.name == "diffuse_green" || $0.name == "g" })
            let ib = props.firstIndex(where: { $0.name == "blue" || $0.name == "diffuse_blue" || $0.name == "b" })
            let hasColor = ir != nil && ig != nil && ib != nil
            let step = max(1, Int((Double(vertexCount) / Double(maxPoints ?? vertexCount)).rounded(.up)))
            var pos: [SIMD3<Float>] = []
            var col: [SIMD3<UInt8>] = []
            pos.reserveCapacity(vertexCount / step + 1)
            if hasColor { col.reserveCapacity(vertexCount / step + 1) }
            var vals = [Double](repeating: 0, count: props.count)

            func colorByte(_ v: Double, _ type: String) -> UInt8 {
                if type.hasPrefix("float") || type == "double" { return UInt8(clamping: Int((v * 255).rounded())) }
                if type == "ushort" || type == "uint16" { return UInt8(clamping: Int(v / 257)) }
                return UInt8(clamping: Int(v))
            }

            if format == "ascii" {
                guard let body = String(data: data[bodyStart...], encoding: .ascii) else { throw PLYError.truncated }
                var n = 0
                for line in body.split(separator: "\n", omittingEmptySubsequences: true) {
                    if n >= vertexCount { break }
                    if n % step == 0 {
                        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
                        var j = 0
                        for (pi, p) in props.enumerated() {
                            if p.isList {
                                let c = j < f.count ? Int(f[j]) ?? 0 : 0
                                j += 1 + c
                            } else {
                                vals[pi] = j < f.count ? Double(f[j]) ?? 0 : 0
                                j += 1
                            }
                        }
                        pos.append(SIMD3(Float(vals[ix]), Float(vals[iy]), Float(vals[iz])))
                        if hasColor, let r = ir, let g = ig, let b = ib {
                            col.append(SIMD3(colorByte(vals[r], props[r].type), colorByte(vals[g], props[g].type), colorByte(vals[b], props[b].type)))
                        }
                    }
                    n += 1
                }
            } else if format == "binary_little_endian" || format == "binary_big_endian" {
                let big = format == "binary_big_endian"
                for p in props {
                    guard size(p.type) != nil, !p.isList || size(p.countType) != nil else {
                        throw PLYError.unsupported("property type \(p.type)")
                    }
                }
                // Type codes avoid string comparisons in the per-vertex loop.
                func code(_ t: String) -> Int {
                    switch t {
                    case "char", "int8": return 0
                    case "uchar", "uint8": return 1
                    case "short", "int16": return 2
                    case "ushort", "uint16": return 3
                    case "int", "int32": return 4
                    case "uint", "uint32": return 5
                    case "float", "float32": return 6
                    default: return 7
                    }
                }
                func readScalar(_ c: Int, _ o: Int) -> Double {
                    let ptr = base + o
                    switch c {
                    case 0: return Double(ptr.load(as: Int8.self))
                    case 1: return Double(ptr.load(as: UInt8.self))
                    case 2:
                        let v = ptr.loadUnaligned(as: Int16.self); return Double(big ? v.byteSwapped : v)
                    case 3:
                        let v = ptr.loadUnaligned(as: UInt16.self); return Double(big ? v.byteSwapped : v)
                    case 4:
                        let v = ptr.loadUnaligned(as: Int32.self); return Double(big ? v.byteSwapped : v)
                    case 5:
                        let v = ptr.loadUnaligned(as: UInt32.self); return Double(big ? v.byteSwapped : v)
                    case 6:
                        let v = ptr.loadUnaligned(as: UInt32.self); return Double(Float(bitPattern: big ? v.byteSwapped : v))
                    default:
                        let v = ptr.loadUnaligned(as: UInt64.self); return Double(bitPattern: big ? v.byteSwapped : v)
                    }
                }
                let codes = props.map { code($0.type) }
                let countCodes = props.map { $0.isList ? code($0.countType) : 0 }
                let sizes = props.map { size($0.type)! }
                let countSizes = props.map { $0.isList ? size($0.countType)! : 0 }
                let lists = props.map { $0.isList }
                let np = props.count
                var o = bodyStart
                let end = raw.count
                for n in 0..<vertexCount {
                    let keep = n % step == 0
                    for pi in 0..<np {
                        if lists[pi] {
                            let cs = countSizes[pi]
                            guard o + cs <= end else { throw PLYError.truncated }
                            let c = Int(readScalar(countCodes[pi], o))
                            o += cs + c * sizes[pi]
                        } else {
                            let s = sizes[pi]
                            guard o + s <= end else { throw PLYError.truncated }
                            if keep { vals[pi] = readScalar(codes[pi], o) }
                            o += s
                        }
                    }
                    if keep {
                        pos.append(SIMD3(Float(vals[ix]), Float(vals[iy]), Float(vals[iz])))
                        if hasColor, let r = ir, let g = ig, let b = ib {
                            col.append(SIMD3(colorByte(vals[r], props[r].type), colorByte(vals[g], props[g].type), colorByte(vals[b], props[b].type)))
                        }
                    }
                }
            } else {
                throw PLYError.unsupported("format \(format)")
            }
            return PointCloud(positions: pos, colors: col, sourceCount: vertexCount)
        }
    }

    /// Number of vertices and faces declared in a PLY header (cheap; reads the header only).
    static func headerCounts(_ url: URL) -> (vertices: Int, faces: Int)? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 64 * 1024), let s = String(data: d, encoding: .ascii) ?? String(data: d, encoding: .isoLatin1) else { return nil }
        var v = 0, f = 0
        for line in s.split(separator: "\n") {
            let t = line.split(separator: " ")
            if t.count >= 3, t[0] == "element" {
                if t[1] == "vertex" { v = Int(t[2].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
                if t[1] == "face" { f = Int(t[2].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
            }
            if line.hasPrefix("end_header") { break }
        }
        return (v, f)
    }

    /// Binary little-endian PLY with float x,y,z and uchar red,green,blue (Blender, CloudCompare, Metashape all read it).
    static func write(_ cloud: PointCloud, to url: URL) throws {
        let n = cloud.count
        let color = cloud.hasColor
        var header = "ply\nformat binary_little_endian 1.0\ncomment written by G-Model\nelement vertex \(n)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        if color { header += "property uchar red\nproperty uchar green\nproperty uchar blue\n" }
        header += "end_header\n"
        let stride = 12 + (color ? 3 : 0)
        // Written in blocks of a million points, so very large clouds never need a second copy in memory.
        FileManager.default.createFile(atPath: url.path, contents: Data(header.utf8))
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        let block = 1_000_000
        var start = 0
        while start < n {
            let m = min(block, n - start)
            var body = Data(count: m * stride)
            body.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
                guard let p = b.baseAddress else { return }
                for j in 0..<m {
                    let i = start + j
                    let o = p + j * stride
                    let v = cloud.positions[i]
                    o.storeBytes(of: v.x.bitPattern.littleEndian, toByteOffset: 0, as: UInt32.self)
                    o.storeBytes(of: v.y.bitPattern.littleEndian, toByteOffset: 4, as: UInt32.self)
                    o.storeBytes(of: v.z.bitPattern.littleEndian, toByteOffset: 8, as: UInt32.self)
                    if color {
                        let c = cloud.colors[i]
                        o.storeBytes(of: c.x, toByteOffset: 12, as: UInt8.self)
                        o.storeBytes(of: c.y, toByteOffset: 13, as: UInt8.self)
                        o.storeBytes(of: c.z, toByteOffset: 14, as: UInt8.self)
                    }
                }
            }
            h.write(body)
            start += m
        }
    }
}
