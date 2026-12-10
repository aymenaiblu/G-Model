import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

/// 360° photos (equirectangular panoramas or raw dual-fisheye frames such as Insta360 .insp) turned into ordinary
/// perspective views that COLMAP, OpenMVS and Object Capture can use.
///
/// Each 360 shot gives 16 views of 90°: 8 around the horizon, 4 looking up 40°, 4 looking down 40°. The area within
/// 30° of straight down (hand, stick, tripod, camera body) is masked. Dual-fisheye views take each view from one lens
/// only (no stitching across lenses); Insta360 files carry the factory lens calibration (unified omnidirectional model
/// with distortion), which is used when present. Views are named `vNN_<shot>.jpg`, so COLMAP can treat the 16 views of
/// a shot as one rig with known relative poses. Checked in validation/panorama-360/.
enum Panorama360 {
    enum Kind: String, Codable {
        case equirectangular = "equirectangular"
        case dualFisheye = "dual-fisheye"
        var label: String { self == .equirectangular ? "equirectangular panoramas" : "dual-fisheye (unstitched) photos" }
    }

    struct Survey {
        var kind: Kind
        var shots: Int
        var width: Int
        var height: Int
        var camera: String
        var calibrated: Bool
        var summary: String {
            "\(shots) 360° \(kind.label)" + (camera.isEmpty ? "" : " · \(camera)")
                + (kind == .dualFisheye ? (calibrated ? " · factory lens calibration" : " · lens model estimated") : "")
        }
    }

    struct ViewSpec { let yaw: Double; let pitch: Double }
    /// 8 around the horizon (offset 22.5° so no view sits on the seam between the two lenses), 4 up, 4 down.
    static let layout: [ViewSpec] = (0..<8).map { ViewSpec(yaw: 22.5 + 45 * Double($0), pitch: 0) }
        + (0..<4).map { ViewSpec(yaw: 45 + 90 * Double($0), pitch: 40) }
        + (0..<4).map { ViewSpec(yaw: 45 + 90 * Double($0), pitch: -40) }
    static let fov = 90.0
    static let nadirMaskDegrees = 30.0

    /// Written next to the views (views360.json); read by InputSet and the COLMAP rig set-up.
    struct Rig: Codable {
        struct View: Codable {
            var prefix: String
            var yaw: Double
            var pitch: Double
            var lens: Int
            /// COLMAP cam_from_rig (rig = the first view's camera): quaternion w, x, y, z and translation (metres).
            var rotation: [Double]
            var translation: [Double]
        }
        var kind: String
        var camera: String
        var calibration: String
        var size: Int
        var fov: Double
        var focal: Double
        var nadirMaskDegrees: Double
        var shots: [String]
        var views: [View]
        var metricBaseline: Bool
    }

    // MARK: Detection

    static func source(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceTypeIdentifierHint: UTType.jpeg.identifier] as CFDictionary)
    }

    static func properties(_ url: URL) -> (w: Int, h: Int, model: String)? {
        guard let s = source(url), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let make = (tiff?[kCGImagePropertyTIFFMake] as? String) ?? ""
        var model = (tiff?[kCGImagePropertyTIFFModel] as? String) ?? ""
        if make.lowercased().contains("arashi") && !model.lowercased().contains("insta360") { model = "Insta360 " + model }
        return (w, h, model)
    }

    /// Equirectangular or dual-fisheye (2:1 frames; dual-fisheye has black corners outside the two lens circles).
    static func detect(_ url: URL) -> Kind? {
        guard let p = properties(url), p.w >= 1000, abs(Double(p.w) / Double(p.h) - 2) < 0.04 else { return nil }
        if url.pathExtension.lowercased() == "insp" { return .dualFisheye }
        guard let s = source(url),
              let t = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                 kCGImageSourceThumbnailMaxPixelSize: 256] as CFDictionary) else { return nil }
        let w = t.width, h = t.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = buf.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(t, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        func lum(_ x0: Int, _ y0: Int) -> Double {
            var s = 0.0, n = 0.0
            for y in y0..<min(h, y0 + 4) { for x in x0..<min(w, x0 + 4) {
                let i = (y * w + x) * 4
                s += 0.3 * Double(buf[i]) + 0.59 * Double(buf[i + 1]) + 0.11 * Double(buf[i + 2]); n += 1
            } }
            return n > 0 ? s / n : 0
        }
        let corners = [lum(0, 0), lum(w - 4, 0), lum(0, h - 4), lum(w - 4, h - 4), lum(w / 2 - 2, 0), lum(w / 2 - 2, h - 4)]
        return corners.allSatisfy { $0 < 28 } ? .dualFisheye : .equirectangular
    }

    /// The 360 photos among `images` (all of the first image's kind and size), or nil when there are none.
    static func survey(_ images: [URL]) -> Survey? {
        guard let first = images.first, let kind = detect(first), let p = properties(first) else { return nil }
        let same = images.filter { u in
            guard let q = properties(u) else { return false }
            return q.w == p.w && q.h == p.h
        }
        let calibrated = kind == .dualFisheye && insta360Lenses(first, width: p.w, height: p.h) != nil
        return Survey(kind: kind, shots: same.count, width: p.w, height: p.h, camera: p.model, calibrated: calibrated)
    }

    // MARK: Lenses

    /// One fisheye lens: projection of a direction (lens frame: x right, y down, z forward) to image pixels.
    struct Lens {
        enum Model {
            /// Unified omnidirectional (Mei) model with radial and tangential distortion, in the raw sensor frame.
            case mei(xi: Double, fx: Double, fy: Double, cx: Double, cy: Double, k1: Double, k2: Double, k3: Double, p1: Double, p2: Double)
            /// Equidistant: r = f θ.
            case equidistant(f: Double, cx: Double, cy: Double)
        }
        var model: Model
        /// Raw sensor pixel → image pixel: u = ur · scale + du, v = vr · scale + dv.
        var scale = 1.0, du = 0.0, dv = 0.0
        var circleCentre: SIMD2<Double>
        var circleRadius: Double
        var lensFromRig: simd_double3x3
        /// Optical centre in the rig frame (metres).
        var centre = SIMD3<Double>(0, 0, 0)
        /// Radial scale found by self-calibration from the overlap of the two lenses (1 = as read).
        var radialScale = 1.0

        func project(_ d: SIMD3<Double>) -> SIMD2<Double>? {
            switch model {
            case .mei(let xi, let fx, let fy, let cx, let cy, let k1, let k2, let k3, let p1, let p2):
                let den = d.z + xi
                guard den > 1e-6 else { return nil }
                let x = d.x / den, y = d.y / den
                let r2 = x * x + y * y
                let rad = 1 + k1 * r2 + k2 * r2 * r2 + k3 * r2 * r2 * r2
                let xd = x * rad + 2 * p1 * x * y + p2 * (r2 + 2 * x * x)
                let yd = y * rad + p1 * (r2 + 2 * y * y) + 2 * p2 * x * y
                return SIMD2((fx * radialScale * xd + cx) * scale + du, (fy * radialScale * yd + cy) * scale + dv)
            case .equidistant(let f, let cx, let cy):
                let th = acos(max(-1, min(1, d.z)))
                let rho = (d.x * d.x + d.y * d.y).squareRoot()
                guard rho > 1e-12 else { return SIMD2(cx, cy) }
                return SIMD2(cx + f * radialScale * th * d.x / rho, cy + f * radialScale * th * d.y / rho)
            }
        }

        /// Pixels per radian at the centre of the lens (sets the size of the views).
        var centralResolution: Double {
            switch model {
            case .mei(let xi, let fx, _, _, _, _, _, _, _, _): return fx * radialScale * scale / (1 + xi)
            case .equidistant(let f, _, _): return f * radialScale
            }
        }
    }

    static let backLens = simd_double3x3(diagonal: SIMD3<Double>(-1, 1, -1))

    /// Number runs like "2_1.948170_4613.730_…" in the file (Insta360 keeps its lens calibration in a trailer).
    static func numberRuns(_ data: Data) -> [String] {
        var runs: [String] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var start = -1
            func isNum(_ c: UInt8) -> Bool { (c >= 48 && c <= 57) || c == 46 || c == 95 || c == 45 }
            for i in 0...b.count {
                let ok = i < b.count && isNum(b[i])
                if ok { if start < 0 { start = i } } else if start >= 0 {
                    // The record starts with "2_" (a stray digit may precede it).
                    if i - start > 60, let j = (start..<(start + 4)).first(where: { b[$0] == 50 && b[$0 + 1] == 95 }) {
                        runs.append(String(decoding: UnsafeBufferPointer(rebasing: b[j..<i]), as: UTF8.self))
                    }
                    start = -1
                }
            }
        }
        return runs
    }

    /// Factory lens models of an Insta360 dual-fisheye photo of size `width` × `height`.
    static func insta360Lenses(_ url: URL, width W: Int, height H: Int) -> [Lens]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        var mei: [[Double]]?
        var circle: [Double]?
        for r in numberRuns(data) {
            let t = r.split(separator: "_").dropFirst().map { Double($0) }
            guard !t.contains(where: { $0 == nil }) else { continue }
            let v = t.compactMap { $0 }
            if mei == nil, v.count >= 38, v[18] == 71, v[37] == 71 { mei = [Array(v[0..<19]), Array(v[19..<38])] }
            if circle == nil, v.count >= 14, v[12] > 1000, v[13] > 1000, v[0] / v[13] > 0.2, v[0] / v[13] < 0.7 { circle = Array(v[0..<14]) }
        }
        guard let m = mei, let c = circle, abs(Double(W) - 2 * Double(H)) < 4 else { return nil }
        var lenses: [Lens] = []
        for k in 0..<2 {
            let L = m[k]
            let rawW = L[16], rawH = L[17]
            let s = Double(H) / rawH                                  // the photo is the square centre of each raw half
            let crop = (rawW / 2 - rawH) / 2
            let du = -(rawW / 2 * Double(k) + crop) * s + Double(k) * Double(W) / 2
            let model = Lens.Model.mei(xi: L[0], fx: L[1], fy: L[2], cx: L[3], cy: L[4], k1: L[11], k2: L[12], k3: L[13], p1: L[14], p2: L[15])
            let cc = SIMD2(c[1 + 7 * k] * s + du, c[2 + 7 * k] * s)
            var lens = Lens(model: model, scale: s, du: du, dv: 0, circleCentre: cc, circleRadius: c[7 * k] * s,
                            lensFromRig: k == 0 ? matrix_identity_double3x3 : backLens)
            if k == 1, abs(L[10]) < 0.1 { lens.centre = SIMD3(0, 0, L[10]) }   // lens separation along the optical axis
            lenses.append(lens)
        }
        return lenses
    }

    /// Lenses for dual-fisheye photos without calibration: equidistant, 200° field, circles centred in each half.
    static func genericLenses(width W: Int, height H: Int) -> [Lens] {
        let R = 0.485 * Double(H), edge = 100 * Double.pi / 180
        return (0..<2).map { k in
            let c = SIMD2(Double(W) / 4 * Double(2 * k + 1), Double(H) / 2)
            return Lens(model: .equidistant(f: R / edge, cx: c.x, cy: c.y), circleCentre: c, circleRadius: R,
                        lensFromRig: k == 0 ? matrix_identity_double3x3 : backLens)
        }
    }

    // MARK: Views

    static func rotX(_ a: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3<Double>(1, 0, 0), SIMD3<Double>(0, cos(a), -sin(a)), SIMD3<Double>(0, sin(a), cos(a))])
    }
    static func rotY(_ a: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3<Double>(cos(a), 0, sin(a)), SIMD3<Double>(0, 1, 0), SIMD3<Double>(-sin(a), 0, cos(a))])
    }
    static func rotZ(_ a: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3<Double>(cos(a), -sin(a), 0), SIMD3<Double>(sin(a), cos(a), 0), SIMD3<Double>(0, 0, 1)])
    }
    /// rig_from_view. Rig frame: x right, y down, z forward (the front lens, or the panorama's centre).
    static func rigFromView(_ v: ViewSpec) -> simd_double3x3 { rotY(v.yaw * .pi / 180) * rotX(v.pitch * .pi / 180) }

    struct RGBA {
        let w: Int, h: Int
        var px: [UInt8]

        init?(_ img: CGImage) {
            let W = img.width, H = img.height
            var buf = [UInt8](repeating: 0, count: W * H * 4)
            let ok: Bool = buf.withUnsafeMutableBytes { p in
                guard let ctx = CGContext(data: p.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
                return true
            }
            if !ok { return nil }
            w = W; h = H; px = buf
        }

        /// Bilinear sample at pixel coordinates (pixel centres at +0.5). `wrapX` for panoramas.
        @inline(__always) func sample(_ u: Double, _ v: Double, wrapX: Bool, into out: UnsafeMutablePointer<UInt8>) {
            var x = u - 0.5, y = v - 0.5
            y = max(0, min(Double(h) - 1.001, y))
            if wrapX { x = x.truncatingRemainder(dividingBy: Double(w)); if x < 0 { x += Double(w) } }
            else { x = max(0, min(Double(w) - 1.001, x)) }
            let x0 = Int(x), y0 = Int(y)
            let x1 = wrapX ? (x0 + 1) % w : min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
            let fx = x - Double(x0), fy = y - Double(y0)
            let i00 = (y0 * w + x0) * 4, i10 = (y0 * w + x1) * 4, i01 = (y1 * w + x0) * 4, i11 = (y1 * w + x1) * 4
            for c in 0..<3 {
                let a = Double(px[i00 + c]) * (1 - fx) + Double(px[i10 + c]) * fx
                let b = Double(px[i01 + c]) * (1 - fx) + Double(px[i11 + c]) * fx
                out[c] = UInt8(max(0, min(255, (a * (1 - fy) + b * fy).rounded())))
            }
            out[3] = 255
        }
    }

    /// One perspective view and its mask (255 = use, 0 = ignore).
    static func render(_ src: RGBA, kind: Kind, lenses: [Lens], view: ViewSpec, lens k: Int, size N: Int, focal f: Double)
        -> (rgba: [UInt8], mask: [UInt8]) {
        var out = [UInt8](repeating: 0, count: N * N * 4)
        var mask = [UInt8](repeating: 0, count: N * N)
        let R = rigFromView(view)
        let nadirCos = cos(nadirMaskDegrees * .pi / 180)
        let lens: Lens? = kind == .dualFisheye ? lenses[k] : nil
        out.withUnsafeMutableBufferPointer { ob in
            mask.withUnsafeMutableBufferPointer { mb in
                let op = ob.baseAddress!, mp = mb.baseAddress!
                DispatchQueue.concurrentPerform(iterations: N) { y in
                    for x in 0..<N {
                        let dv = simd_normalize(SIMD3((Double(x) + 0.5 - Double(N) / 2) / f, (Double(y) + 0.5 - Double(N) / 2) / f, 1))
                        let d = R * dv
                        let o = y * N + x
                        let p = op + o * 4
                        p[3] = 255
                        if d.y > nadirCos { continue }                        // near straight down: masked, black
                        if let lens {
                            guard let uv = lens.project(lens.lensFromRig * d),
                                  simd_length(uv - lens.circleCentre) < lens.circleRadius * 0.985,
                                  uv.x >= 0, uv.y >= 0, uv.x < Double(src.w), uv.y < Double(src.h) else { continue }
                            src.sample(uv.x, uv.y, wrapX: false, into: p)
                        } else {
                            let lon = atan2(d.x, d.z), lat = asin(max(-1, min(1, -d.y)))
                            src.sample((lon / (2 * .pi) + 0.5) * Double(src.w), (0.5 - lat / .pi) * Double(src.h), wrapX: true, into: p)
                        }
                        mp[o] = 255
                    }
                }
            }
        }
        return (out, mask)
    }

    static func writeJPEG(_ rgba: [UInt8], size N: Int, to url: URL) throws {
        var data = rgba
        let img: CGImage? = data.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: N, height: N, bitsPerComponent: 8, bytesPerRow: N * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        guard let img, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw GModelError.unsupported("Could not write \(url.lastPathComponent).")
        }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw GModelError.unsupported("Could not write \(url.lastPathComponent).") }
    }

    static func writeMask(_ mask: [UInt8], size N: Int, to url: URL) throws {
        var data = mask
        let img: CGImage? = data.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: N, height: N, bitsPerComponent: 8, bytesPerRow: N,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage()
        }
        guard let img, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw GModelError.unsupported("Could not write \(url.lastPathComponent).")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw GModelError.unsupported("Could not write \(url.lastPathComponent).") }
    }

    /// COLMAP cam_from_rig of every view, with the first view's camera as the rig frame.
    static func rigPoses(_ specs: [ViewSpec], lensOf: [Int], centres: [SIMD3<Double>]) -> [(q: [Double], t: [Double])] {
        let R0 = rigFromView(specs[0]), c0 = centres[lensOf[0]]
        return specs.indices.map { k in
            let Rk = rigFromView(specs[k]), ck = centres[lensOf[k]]
            let Rc = Rk.transpose * R0
            let t = Rk.transpose * (c0 - ck)
            let q = simd_quatd(Rc)
            return ([q.real, q.imag.x, q.imag.y, q.imag.z], [t.x, t.y, t.z])
        }
    }

    // MARK: Self-calibration from the lens overlap

    /// Grey levels of an image, for the overlap search.
    struct Grey {
        let w: Int, h: Int
        var v: [Float]
        init(_ s: RGBA) {
            w = s.w; h = s.h
            v = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { v[i] = 0.3 * Float(s.px[i * 4]) + 0.59 * Float(s.px[i * 4 + 1]) + 0.11 * Float(s.px[i * 4 + 2]) }
        }
        @inline(__always) func sample(_ u: Double, _ y: Double) -> Float {
            let x = max(0, min(Double(w) - 1.001, u - 0.5)), yy = max(0, min(Double(h) - 1.001, y - 0.5))
            let x0 = Int(x), y0 = Int(yy), fx = Float(x - Double(x0)), fy = Float(yy - Double(y0))
            let a = v[y0 * w + x0] * (1 - fx) + v[y0 * w + x0 + 1] * fx
            let b = v[(y0 + 1) * w + x0] * (1 - fx) + v[(y0 + 1) * w + x0 + 1] * fx
            return a * (1 - fy) + b * fy
        }
    }

    /// One lens seen through a small virtual view (grey levels and validity).
    static func lensView(_ g: Grey, _ lens: Lens, yaw: Double, pitch: Double, size N: Int = 256, fov: Double = 40) -> ([Float], [Bool]) {
        let f = Double(N) / 2 / tan(fov * .pi / 360)
        let R = rigFromView(ViewSpec(yaw: yaw, pitch: pitch))
        var out = [Float](repeating: 0, count: N * N), ok = [Bool](repeating: false, count: N * N)
        out.withUnsafeMutableBufferPointer { ob in
            ok.withUnsafeMutableBufferPointer { kb in
                let op = ob.baseAddress!, kp = kb.baseAddress!
                DispatchQueue.concurrentPerform(iterations: N) { y in
                    for x in 0..<N {
                        let d = R * simd_normalize(SIMD3((Double(x) + 0.5 - Double(N) / 2) / f, (Double(y) + 0.5 - Double(N) / 2) / f, 1))
                        guard let uv = lens.project(lens.lensFromRig * d), simd_length(uv - lens.circleCentre) < lens.circleRadius * 0.985,
                              uv.x >= 0, uv.y >= 0, uv.x < Double(g.w), uv.y < Double(g.h) else { continue }
                        op[y * N + x] = g.sample(uv.x, uv.y)
                        kp[y * N + x] = true
                    }
                }
            }
        }
        return (out, ok)
    }

    static let seams: [(Double, Double)] = [(90, 0), (-90, 0), (90, 35), (-90, 35), (90, -35), (-90, -35)]

    /// Disagreement of the two lenses where they overlap: 1 − correlation of gradient magnitudes, summed over the seams.
    static func overlapScore(_ shots: [Grey], _ lenses: [Lens]) -> Double {
        var total = 0.0
        let N = 256
        for g in shots {
            for (yaw, pitch) in seams {
                let (a, ma) = lensView(g, lenses[0], yaw: yaw, pitch: pitch, size: N)
                let (b, mb) = lensView(g, lenses[1], yaw: yaw, pitch: pitch, size: N)
                var xs: [Double] = [], ys: [Double] = []
                for y in 1..<(N - 1) { for x in 1..<(N - 1) {
                    let i = y * N + x
                    guard ma[i], mb[i], ma[i - 1], ma[i + 1], ma[i - N], ma[i + N], mb[i - 1], mb[i + 1], mb[i - N], mb[i + N] else { continue }
                    xs.append(Double(hypot(a[i + 1] - a[i - 1], a[i + N] - a[i - N])))
                    ys.append(Double(hypot(b[i + 1] - b[i - 1], b[i + N] - b[i - N])))
                } }
                guard xs.count > 500 else { continue }
                let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
                var sxy = 0.0, sxx = 0.0, syy = 0.0
                for k in xs.indices { let p = xs[k] - mx, q = ys[k] - my; sxy += p * q; sxx += p * p; syy += q * q }
                total += 1 - sxy / ((sxx * syy).squareRoot() + 1e-9)
            }
        }
        return total
    }

    /// Fits a common radial scale for both lenses and a small rotation of the back lens so that the two lenses agree
    /// where they overlap (coordinate descent). Returns the adjusted lenses and a description.
    static func selfCalibrate(_ lenses: [Lens], shots: [Grey], cancel: CancelFlag) -> ([Lens], String) {
        let back = lenses[1].lensFromRig
        func apply(_ p: [Double]) -> [Lens] {
            var l = lenses
            l[0].radialScale = p[0]
            l[1].radialScale = p[0]
            l[1].lensFromRig = back * (rotY(p[1] * .pi / 180) * rotX(p[2] * .pi / 180) * rotZ(p[3] * .pi / 180))
            return l
        }
        var p = [1.0, 0, 0, 0]
        let start = overlapScore(shots, apply(p))
        var best = start
        for step in [0.02, 0.01, 0.005, 0.0025, 0.00125] {
            for _ in 0..<6 {
                var moved = false
                for which in 0..<4 {
                    for sgn in [1.0, -1.0] {
                        if cancel.isCancelled { return (lenses, "") }
                        var q = p
                        q[which] += sgn * step * (which == 0 ? 1 : 40)
                        let sc = overlapScore(shots, apply(q))
                        if sc < best - 1e-6 { best = sc; p = q; moved = true }
                    }
                }
                if !moved { break }
            }
        }
        guard best < start else { return (lenses, "") }
        return (apply(p), String(format: "self-calibrated from the overlap of the two lenses: radial scale %.4f, back lens rotated by %.2f°, %.2f°, %.2f° (yaw, pitch, roll); overlap disagreement %.3f → %.3f",
                                 p[0], p[1], p[2], p[3], start, best))
    }

    // MARK: Preparation

    /// Writes `out/images/vNN_<shot>.jpg`, `out/masks/<view>.png` and `out/views360.json` for every 360 photo.
    static func prepare(_ images: [URL], survey: Survey, out: URL, ctx: PipelineContext) throws -> Rig {
        let fm = FileManager.default
        let started = Date()
        let imgDir = out.appendingPathComponent("images", isDirectory: true)
        let maskDir = out.appendingPathComponent("masks", isDirectory: true)
        try? fm.removeItem(at: out)
        try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: maskDir, withIntermediateDirectories: true)
        let name = "Prepare 360° views"
        ctx.step(name, .running, 0, "")

        let shots = images.filter { u in
            guard let p = properties(u) else { return false }
            return p.w == survey.width && p.h == survey.height
        }
        guard !shots.isEmpty else { throw GModelError.noImages }
        var lenses: [Lens] = []
        var calibration = "equirectangular panorama (exact projection)"
        if survey.kind == .dualFisheye {
            if let l = insta360Lenses(shots[0], width: survey.width, height: survey.height) {
                lenses = l
                calibration = "factory lens calibration read from the file (unified omnidirectional model with distortion)"
            } else {
                lenses = genericLenses(width: survey.width, height: survey.height)
                calibration = "estimated lens model (equidistant, 200° field); no calibration found in the file"
            }
            // Refine on up to three shots spread through the set, so the two lenses agree where they overlap.
            ctx.step("Calibrate lenses from their overlap", .running, 0, "")
            let t0 = Date()
            let picks = Array(Set([0, shots.count / 2, shots.count - 1])).sorted().prefix(3)
            let greys: [Grey] = picks.compactMap { i in
                guard let s = source(shots[i]), let cg = CGImageSourceCreateImageAtIndex(s, 0, nil), let rgba = RGBA(cg) else { return nil }
                return Grey(rgba)
            }
            let (fitted, note) = greys.isEmpty ? (lenses, "") : selfCalibrate(lenses, shots: greys, cancel: ctx.cancel)
            if ctx.cancel.isCancelled { throw GModelError.cancelled }
            if !note.isEmpty {
                lenses = fitted
                calibration += "; " + note
            }
            ctx.step("Calibrate lenses from their overlap", note.isEmpty ? .skipped : .done, Date().timeIntervalSince(t0), "")
            ctx.log("360: " + calibration)
        }
        let specs = layout
        let lensOf = specs.map { v -> Int in
            guard survey.kind == .dualFisheye else { return 0 }
            return (rigFromView(v) * SIMD3(0, 0, 1)).z >= 0 ? 0 : 1          // the lens facing the view
        }
        let perRadian = survey.kind == .dualFisheye ? lenses[0].centralResolution : Double(survey.width) / (2 * .pi)
        let focal = perRadian > 0 ? perRadian : 500
        var size = Int((2 * focal * tan(fov * .pi / 360) / 16).rounded()) * 16
        size = max(640, min(2400, size))
        let f = Double(size) / 2 / tan(fov * .pi / 360)

        var shotNames: [String] = []
        for (i, url) in shots.enumerated() {
            if ctx.cancel.isCancelled { throw GModelError.cancelled }
            guard let s = source(url), let cg = CGImageSourceCreateImageAtIndex(s, 0, nil), let src = RGBA(cg) else {
                ctx.log("360: could not read \(url.lastPathComponent); skipped")
                continue
            }
            var base = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " ", with: "_")
            if shotNames.contains(base) { base += "_\(i)" }
            shotNames.append(base)
            for (k, v) in specs.enumerated() {
                let r = render(src, kind: survey.kind, lenses: lenses, view: v, lens: lensOf[k], size: size, focal: f)
                let file = String(format: "v%02d_", k) + base + ".jpg"
                try writeJPEG(r.rgba, size: size, to: imgDir.appendingPathComponent(file))
                try writeMask(r.mask, size: size, to: maskDir.appendingPathComponent(file + ".png"))
            }
            ctx.progress(0.02 + 0.06 * Double(i + 1) / Double(shots.count))
        }
        guard !shotNames.isEmpty else { throw GModelError.noImages }
        let centres = survey.kind == .dualFisheye ? lenses.map { $0.centre } : [SIMD3<Double>(0, 0, 0)]
        let poses = rigPoses(specs, lensOf: lensOf, centres: centres)
        let rig = Rig(kind: survey.kind.rawValue, camera: survey.camera, calibration: calibration, size: size, fov: fov, focal: f,
                      nadirMaskDegrees: nadirMaskDegrees, shots: shotNames,
                      views: specs.indices.map { k in
                          Rig.View(prefix: String(format: "v%02d_", k), yaw: specs[k].yaw, pitch: specs[k].pitch, lens: lensOf[k],
                                   rotation: poses[k].q, translation: poses[k].t)
                      },
                      metricBaseline: centres.contains { simd_length($0) > 0 })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(rig).write(to: out.appendingPathComponent("views360.json"))
        ctx.step(name, .done, Date().timeIntervalSince(started), "\(shotNames.count) shots → \(shotNames.count * specs.count) views of \(size) px")
        ctx.log("360: \(shotNames.count) shots, \(specs.count) views each, \(size)×\(size) px, focal \(String(format: "%.1f", f)) px; \(calibration)")
        return rig
    }

    /// COLMAP rig configuration (one rig, the 16 views; JSON quaternions are w, x, y, z).
    static func colmapRigConfig(_ rig: Rig) -> Data? {
        let cams: [[String: Any]] = rig.views.enumerated().map { k, v in
            k == 0 ? ["image_prefix": v.prefix, "ref_sensor": true]
                   : ["image_prefix": v.prefix, "cam_from_rig_rotation": v.rotation, "cam_from_rig_translation": v.translation]
        }
        return try? JSONSerialization.data(withJSONObject: [["cameras": cams]], options: [.prettyPrinted])
    }
}
