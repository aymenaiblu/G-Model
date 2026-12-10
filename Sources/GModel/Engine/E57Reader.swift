import Foundation
import simd

/// Reads ASTM E57 point clouds (Leica, Faro, Trimble, ReCap and CloudCompare exports).
/// Supports every scan in the file with its pose, Cartesian or spherical coordinates, Float, Integer and
/// ScaledInteger fields with the bit-pack codec, invalid-point flags, RGB colour (any range) or intensity.
/// Mirrors validation/e57-import/e57read.py, which matches libE57 exactly on posed scaled-integer,
/// spherical and libE57-written files.
enum E57Reader {
    struct Result {
        var positions: [SIMD3<Double>]
        var colors: [SIMD3<UInt8>]
        var total: Int          // valid points in the file
        var scans: Int
    }

    private struct File {
        let data: Data
        let page: Int

        init(_ url: URL) throws {
            let d = try Data(contentsOf: url, options: .alwaysMapped)
            guard d.count >= 48, d.prefix(8) == Data("ASTM-E57".utf8) else {
                throw GModelError.unsupported("\(url.lastPathComponent) is not an E57 file.")
            }
            data = d
            page = Int(d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt64.self) })
            guard page > 4 else { throw GModelError.unsupported("Unsupported E57 page size.") }
        }

        func u64(_ o: Int) -> Int { Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }) }

        /// `n` logical bytes starting at a physical offset (page checksums skipped).
        func logical(_ phys: Int, _ n: Int) -> [UInt8] {
            var out = [UInt8]()
            out.reserveCapacity(n)
            var p = phys
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                while out.count < n && p < raw.count {
                    let inPage = p % page
                    let take = min(n - out.count, page - 4 - inPage, raw.count - p)
                    if take <= 0 { break }
                    out.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[p..<(p + take)]))
                    p += take
                    if p % page == page - 4 { p += 4 }
                }
            }
            return out
        }

        /// Physical offset after moving `n` logical bytes from `phys`.
        func advance(_ phys: Int, by n: Int) -> Int {
            let l = (phys / page) * (page - 4) + phys % page + n
            return (l / (page - 4)) * page + l % (page - 4)
        }
    }

    /// LSB-first bit stream for one Integer / ScaledInteger field, fed packet by packet.
    private struct Bits {
        let n: Int
        var buf: [UInt8] = []
        var pos = 0
        mutating func feed(_ b: ArraySlice<UInt8>) {
            let drop = pos / 8
            if drop > 0 { buf.removeFirst(drop); pos -= drop * 8 }
            buf.append(contentsOf: b)
        }
        var available: Int { n == 0 ? Int.max : (buf.count * 8 - pos) / n }
        mutating func take() -> UInt64 {
            if n == 0 { return 0 }
            var v: UInt64 = 0, got = 0
            while got < n {
                let byte = UInt64(buf[pos / 8]), off = pos % 8
                let k = min(8 - off, n - got)
                v |= ((byte >> UInt64(off)) & ((1 << UInt64(k)) - 1)) << UInt64(got)
                got += k
                pos += k
            }
            return v
        }
    }

    private enum Kind { case float(Int), integer(Int64, Double?, Double) }   // float width; integer min, scale, offset

    private final class Field {
        let name: String
        let kind: Kind
        var bits: Bits
        var bytes: [UInt8] = []
        var values: [Double] = []
        var minimum: Double = 0
        var maximum: Double = 255
        init(name: String, kind: Kind, bits: Int) {
            self.name = name
            self.kind = kind
            self.bits = Bits(n: bits)
        }
    }

    // XML helpers (the E57 namespace is the default one, so local names are used).
    private static func child(_ e: XMLElement?, _ name: String) -> XMLElement? {
        e?.children?.compactMap { $0 as? XMLElement }.first { ($0.localName ?? $0.name) == name }
    }
    private static func children(_ e: XMLElement?) -> [XMLElement] { e?.children?.compactMap { $0 as? XMLElement } ?? [] }
    private static func attr(_ e: XMLElement, _ n: String) -> String? { e.attribute(forName: n)?.stringValue }
    /// An empty Float or Integer element means 0 (libE57 writes zeros that way).
    private static func num(_ e: XMLElement?) -> Double {
        guard let t = e?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return 0 }
        return Double(t) ?? 0
    }

    static func read(_ url: URL, maxPoints: Int, progress: ((Double) -> Void)? = nil) throws -> Result {
        let f = try File(url)
        let xmlData = Data(f.logical(f.u64(24), f.u64(32)))
        let doc = try XMLDocument(data: xmlData, options: [])
        guard let root = doc.rootElement() else { throw GModelError.unsupported("The E57 file has no XML section.") }
        let scans = children(child(root, "data3D"))
        guard !scans.isEmpty else { throw GModelError.noModel("The E57 file contains no 3D scans (it may hold images only).") }
        var total = 0
        for sc in scans {
            if let pts = child(sc, "points"), let c = attr(pts, "recordCount"), let k = Int(c) { total += k }
        }
        let stride = max(1, Int((Double(total) / Double(max(1, maxPoints))).rounded(.up)))
        var positions: [SIMD3<Double>] = []
        var colors: [SIMD3<UInt8>] = []
        positions.reserveCapacity(min(total, maxPoints) + 16)
        colors.reserveCapacity(min(total, maxPoints) + 16)
        var keptValid = 0
        var counter = 0
        var doneRecords = 0

        for sc in scans {
            guard let pts = child(sc, "points"), let n = Int(attr(pts, "recordCount") ?? ""), n > 0,
                  let off = Int(attr(pts, "fileOffset") ?? "") else { continue }
            var fields: [Field] = []
            for c in children(child(pts, "prototype")) {
                let name = c.localName ?? c.name ?? ""
                let t = attr(c, "type") ?? ""
                if t == "Float" {
                    let fd = Field(name: name, kind: .float(attr(c, "precision") == "single" ? 4 : 8), bits: 0)
                    fd.minimum = Double(attr(c, "minimum") ?? "") ?? 0
                    fd.maximum = Double(attr(c, "maximum") ?? "") ?? 1
                    fields.append(fd)
                } else if t == "Integer" || t == "ScaledInteger" {
                    let lo = Int64(attr(c, "minimum") ?? "0") ?? 0, hi = Int64(attr(c, "maximum") ?? "0") ?? 0
                    var bits = 0
                    if hi > lo {
                        let range = UInt64(bitPattern: hi &- lo)
                        bits = range == UInt64.max ? 64 : 64 - (range).leadingZeroBitCount
                    }
                    let scale = t == "ScaledInteger" ? (Double(attr(c, "scale") ?? "1") ?? 1) : nil
                    let fd = Field(name: name, kind: .integer(lo, scale, Double(attr(c, "offset") ?? "0") ?? 0), bits: bits)
                    fd.minimum = Double(lo)
                    fd.maximum = Double(hi)
                    fields.append(fd)
                } else {
                    throw GModelError.unsupported("E57 field \(name) has an unsupported type (\(t)).")
                }
            }
            guard !fields.isEmpty else { continue }

            // Section header → first data packet.
            let sec = f.logical(off, 32)
            guard sec.count == 32, sec[0] == 1 else { throw GModelError.unsupported("Damaged E57 compressed-vector section.") }
            var p = sec.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 16, as: UInt64.self)) }
            var done = [Int](repeating: 0, count: fields.count)
            while (done.min() ?? n) < n && p < f.data.count {
                let hdr = f.logical(p, 6)
                guard hdr.count == 6 else { break }
                let ptype = hdr[0]
                let plen = Int(UInt16(hdr[2]) | UInt16(hdr[3]) << 8) + 1
                let pkt = f.logical(p, plen)
                p = f.advance(p, by: plen)
                guard ptype == 1 else { continue }          // index and empty packets carry no data
                let cnt = Int(UInt16(pkt[4]) | UInt16(pkt[5]) << 8)
                guard cnt == fields.count else { throw GModelError.unsupported("Unexpected E57 packet layout.") }
                var q = 6 + 2 * cnt
                for (k, fd) in fields.enumerated() {
                    let len = Int(UInt16(pkt[6 + 2 * k]) | UInt16(pkt[7 + 2 * k]) << 8)
                    let slice = pkt[q..<min(pkt.count, q + len)]
                    q += len
                    switch fd.kind {
                    case .float(let w):
                        fd.bytes.append(contentsOf: slice)
                        let m = min(fd.bytes.count / w, n - done[k])
                        fd.bytes.withUnsafeBytes { raw in
                            for i in 0..<m {
                                fd.values.append(w == 4 ? Double(raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self))
                                                        : raw.loadUnaligned(fromByteOffset: i * 8, as: Double.self))
                            }
                        }
                        fd.bytes.removeFirst(m * w)
                        done[k] += m
                    case .integer(let lo, let scale, let offset):
                        fd.bits.feed(slice)
                        let m = min(fd.bits.available, n - done[k])
                        for _ in 0..<m {
                            let v = Double(lo &+ Int64(bitPattern: fd.bits.take()))
                            fd.values.append(scale.map { v * $0 + offset } ?? v)
                        }
                        done[k] += m
                    }
                }
                progress?(Double(doneRecords + (done.min() ?? 0)) / Double(max(1, total)))
            }
            doneRecords += n

            // Assemble this scan.
            func values(_ name: String) -> [Double]? { fields.first { $0.name == name }?.values }
            func field(_ name: String) -> Field? { fields.first { $0.name == name } }
            let cx = values("cartesianX"), cy = values("cartesianY"), cz = values("cartesianZ")
            let sr = values("sphericalRange"), sa = values("sphericalAzimuth"), se = values("sphericalElevation")
            let invalid = values("cartesianInvalidState") ?? values("sphericalInvalidState")
            var R = matrix_identity_double3x3, T = SIMD3<Double>.zero
            if let pose = child(sc, "pose") {
                if let q = child(pose, "rotation") {
                    let w = num(child(q, "w")), x = num(child(q, "x")), y = num(child(q, "y")), z = num(child(q, "z"))
                    if w != 0 || x != 0 || y != 0 || z != 0 {
                        R = simd_double3x3(rows: [
                            SIMD3(1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)),
                            SIMD3(2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)),
                            SIMD3(2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y))])
                    }
                }
                if let t = child(pose, "translation") { T = SIMD3(num(child(t, "x")), num(child(t, "y")), num(child(t, "z"))) }
            }
            let red = field("colorRed"), green = field("colorGreen"), blue = field("colorBlue")
            let inten = field("intensity")
            var iLo = 0.0, iHi = 1.0
            if let iv = inten?.values, !iv.isEmpty, red == nil {
                iLo = iv.min() ?? 0
                iHi = iv.max() ?? 1
            }
            func byte(_ fd: Field, _ i: Int) -> UInt8 {
                let v = (fd.values[i] - fd.minimum) / max(fd.maximum - fd.minimum, 1) * 255
                return UInt8(clamping: Int((v + 0.5).rounded(.down)))
            }
            for i in 0..<n {
                if let inv = invalid, i < inv.count, inv[i] != 0 { continue }
                keptValid += 1
                defer { counter += 1 }
                guard counter % stride == 0 else { continue }
                var pnt: SIMD3<Double>
                if let cx, let cy, let cz, i < cx.count, i < cy.count, i < cz.count {
                    pnt = SIMD3(cx[i], cy[i], cz[i])
                } else if let sr, let sa, let se, i < sr.count, i < sa.count, i < se.count {
                    pnt = SIMD3(sr[i] * cos(se[i]) * cos(sa[i]), sr[i] * cos(se[i]) * sin(sa[i]), sr[i] * sin(se[i]))
                } else { continue }
                positions.append(R * pnt + T)
                if let red, let green, let blue, i < red.values.count, i < green.values.count, i < blue.values.count {
                    colors.append(SIMD3(byte(red, i), byte(green, i), byte(blue, i)))
                } else if let inten, i < inten.values.count {
                    let g = UInt8(clamping: Int(((inten.values[i] - iLo) / max(iHi - iLo, 1e-12) * 255 + 0.5).rounded(.down)))
                    colors.append(SIMD3(g, g, g))
                } else {
                    colors.append(SIMD3(200, 200, 200))
                }
            }
        }
        guard !positions.isEmpty else { throw GModelError.noModel("No valid points were found in the E57 file.") }
        return Result(positions: positions, colors: colors, total: keptValid, scans: scans.count)
    }
}

/// ASCII point clouds: PTS (ReCap / Leica export), XYZ, TXT and CSV. Columns: x y z, optionally
/// intensity and/or r g b (PTS: x y z intensity r g b).
enum ASCIIPointReader {
    static func read(_ url: URL, maxPoints: Int) throws -> E57Reader.Result {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        // Count lines first so the cloud can be thinned evenly.
        var lines = 0
        data.withUnsafeBytes { raw in for b in raw where b == 10 { lines += 1 } }
        let stride = max(1, Int((Double(lines) / Double(max(1, maxPoints))).rounded(.up)))
        var pos: [SIMD3<Double>] = []
        var col: [SIMD3<UInt8>] = []
        var valid = 0
        var lineNo = 0
        let ext = url.pathExtension.lowercased()
        var text = ""
        data.withUnsafeBytes { raw in text = String(decoding: raw, as: UTF8.self) }
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," || $0 == ";" }).compactMap { Double($0) }
            guard f.count >= 3 else { continue }             // header, count line or comment
            valid += 1
            defer { lineNo += 1 }
            guard lineNo % stride == 0 else { continue }
            pos.append(SIMD3(f[0], f[1], f[2]))
            var rgb: [Double]?
            if f.count >= 7 { rgb = Array(f[4...6]) }                         // x y z i r g b
            else if f.count == 6 { rgb = Array(f[3...5]) }                    // x y z r g b
            if let c = rgb {
                let k = c.contains { $0 > 1 } ? 1.0 : 255.0
                col.append(SIMD3(UInt8(clamping: Int(c[0] * k)), UInt8(clamping: Int(c[1] * k)), UInt8(clamping: Int(c[2] * k))))
            } else if f.count >= 4 {
                // intensity only (PTS: -2048…2047, or 0…1, or 0…255)
                let i = f[3]
                let g = ext == "pts" && (i < 0 || i > 255) ? (i + 2048) / 4095 * 255 : (i <= 1 ? i * 255 : i)
                let b = UInt8(clamping: Int(g))
                col.append(SIMD3(b, b, b))
            } else {
                col.append(SIMD3(200, 200, 200))
            }
        }
        guard !pos.isEmpty else { throw GModelError.noModel("No points were found in \(url.lastPathComponent).") }
        return E57Reader.Result(positions: pos, colors: col, total: valid, scans: 1)
    }
}
