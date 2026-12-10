import Foundation
import CoreGraphics
import simd

/// A plan cut (horizontal, at a height) or a vertical section along a line A–A′ drawn on the plan,
/// with the depth of what is shown beyond the cut, and its annotations.
struct CutDefinition: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case plan = "Plan", section = "Section" }
    var id = UUID()
    var name: String
    var kind: Kind
    var height: Double = 0                  // plan: cut height (Z)
    var a: [Double] = [0, 0]                // section: A in plan coordinates (X, Y)
    var b: [Double] = [1, 0]                // section: A′
    var depth: Double = 1                   // how far beyond the cut is shown
    var thickness: Double = 0.02            // cut band
    var flip = false                        // section: look the other way
    var annotations: [DrawingAnnotation] = []

    var A: SIMD2<Double> { SIMD2(a[0], a[1]) }
    var B: SIMD2<Double> { SIMD2(b[0], b[1]) }
    var length: Double { simd_length(B - A) }
    /// Section: unit direction A→A′ and the viewing direction (normal) in plan.
    var axes: (e: SIMD2<Double>, n: SIMD2<Double>) {
        let d = B - A
        let L = max(simd_length(d), 1e-12)
        let e = d / L
        let n = SIMD2(-e.y, e.x) * (flip ? -1 : 1)
        return (e, n)
    }
}

/// Notes and dimensions drawn on a plan or section, in drawing coordinates (u, v).
struct DrawingAnnotation: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case dimension = "Aligned dimension", horizontal = "Horizontal dimension", vertical = "Vertical dimension"
        case level = "Level", text = "Note"
    }
    var id = UUID()
    var kind: Kind
    var points: [[Double]]
    var offset: Double = 0                  // dimension line offset (drawing units)
    var text = ""
    var p: [SIMD2<Double>] { points.map { SIMD2($0[0], $0[1]) } }
}

enum SectionColour: String, CaseIterable, Identifiable, Codable {
    case grey = "Grey", photo = "Photo colour", depth = "By depth", height = "By height"
    var id: String { rawValue }
}

struct SectionStyle: Equatable {
    var colour: SectionColour = .grey
    var opacity: Double = 0.55              // of what lies beyond / below the cut
    var pointSize = 2
    var darkPaper = true
    var cutRGB: SIMD3<Double> = SIMD3(0.96, 0.62, 0.18)
}

/// The rendered layers of one cut: what lies beyond (faded by distance) and the cut itself, as images in
/// drawing coordinates, plus the traced outline of the cut and the cut points for snapping.
struct SectionLayer {
    var u0 = 0.0, v0 = 0.0, pixel = 1.0
    var width = 0, height = 0
    var beyond: CGImage?
    var cut: CGImage?
    var depthBuffer: [Float] = []            // distance beyond the cut of the nearest point per pixel (row 0 = top)
    var heightBuffer: [Float] = []           // Z of that point
    var cutPoints: [SIMD2<Float>] = []
    var outlines: [Geometry.Polyline] = []
    var bounds = (u0: 0.0, v0: 0.0, u1: 1.0, v1: 1.0)
    var cutCount = 0
    var beyondCount = 0

    /// Z and depth of the nearest visible point at a drawing position.
    func sample(u: Double, v: Double) -> (z: Float, depth: Float)? {
        let x = Int((u - u0) / pixel), y = height - 1 - Int((v - v0) / pixel)
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let i = y * width + x
        guard i < depthBuffer.count, depthBuffer[i].isFinite else { return nil }
        return (heightBuffer[i], depthBuffer[i])
    }
}

/// Mirrors validation/sections/sections.py.
enum Sections {
    /// Drawing coordinates (u, v), distance beyond the cut s, and whether the point lies within the section's length.
    @inline(__always)
    static func frame(_ p: SIMD3<Float>, _ cut: CutDefinition, e: SIMD2<Double>, n: SIMD2<Double>) -> (u: Double, v: Double, s: Double, inside: Bool) {
        if cut.kind == .plan {
            return (Double(p.x), Double(p.y), cut.height - Double(p.z), true)
        }
        let q = SIMD2(Double(p.x) - cut.a[0], Double(p.y) - cut.a[1])
        let u = simd_dot(q, e)
        return (u, Double(p.z), simd_dot(q, n), u >= 0 && u <= cut.length)
    }

    static func ramp(_ k: Double) -> SIMD3<Double> {
        // blue → cyan → green → yellow → red
        let t = max(0, min(1, k))
        let stops: [SIMD3<Double>] = [SIMD3(0.2, 0.3, 0.9), SIMD3(0.1, 0.8, 0.9), SIMD3(0.2, 0.8, 0.3), SIMD3(0.95, 0.85, 0.2), SIMD3(0.9, 0.25, 0.15)]
        let x = t * Double(stops.count - 1)
        let i = min(stops.count - 2, Int(x))
        let f = x - Double(i)
        return stops[i] * (1 - f) + stops[i + 1] * f
    }

    /// Renders a cut. `window` limits the rendering to part of the drawing (for sharp zoomed views).
    static func render(points P: [SIMD3<Float>], colors C: [SIMD3<UInt8>], cut: CutDefinition, style: SectionStyle,
                       maxPixels: Int = 3000, window: (u0: Double, v0: Double, u1: Double, v1: Double)? = nil,
                       outlines: Bool = true) -> SectionLayer {
        let (e, n) = cut.axes
        let half = cut.thickness / 2
        var layer = SectionLayer()
        // Bounds of everything shown.
        var lo = SIMD2<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        var zlo = Double.greatestFiniteMagnitude, zhi = -zlo
        var shown = 0
        for p in P {
            let f = frame(p, cut, e: e, n: n)
            guard f.inside, f.s >= -half, f.s <= cut.depth else { continue }
            lo = simd_min(lo, SIMD2(f.u, f.v)); hi = simd_max(hi, SIMD2(f.u, f.v))
            zlo = min(zlo, Double(p.z)); zhi = max(zhi, Double(p.z))
            shown += 1
        }
        guard shown > 0 else { return layer }
        if cut.kind == .section { lo.x = 0; hi.x = max(hi.x, cut.length) }
        layer.bounds = (lo.x, lo.y, hi.x, hi.y)
        var w0 = lo, w1 = hi
        if let w = window { w0 = SIMD2(max(lo.x, w.u0), max(lo.y, w.v0)); w1 = SIMD2(min(hi.x, w.u1), min(hi.y, w.v1)) }
        let span = max(w1.x - w0.x, w1.y - w0.y, 1e-9)
        let pixel = span / Double(maxPixels)
        let W = max(1, Int(ceil((w1.x - w0.x) / pixel)) + 1), H = max(1, Int(ceil((w1.y - w0.y) / pixel)) + 1)
        layer.u0 = w0.x; layer.v0 = w0.y; layer.pixel = pixel; layer.width = W; layer.height = H
        var zbuf = [Float](repeating: .infinity, count: W * H)
        var hbuf = [Float](repeating: 0, count: W * H)
        var rgba = [UInt8](repeating: 0, count: W * H * 4)
        var cutRGBA = [UInt8](repeating: 0, count: W * H * 4)
        var cutPts: [SIMD2<Float>] = []
        let dark = style.darkPaper
        let r = max(1, style.pointSize)
        let cutCol = dark ? style.cutRGB : SIMD3<Double>(0, 0, 0)
        let cb = SIMD3<UInt8>(UInt8(cutCol.x * 255), UInt8(cutCol.y * 255), UInt8(cutCol.z * 255))
        for (i, p) in P.enumerated() {
            let f = frame(p, cut, e: e, n: n)
            guard f.inside, f.s >= -half, f.s <= cut.depth else { continue }
            let x = Int((f.u - w0.x) / pixel), y = H - 1 - Int((f.v - w0.y) / pixel)
            if abs(f.s) <= half {
                layer.cutCount += 1
                cutPts.append(SIMD2(Float(f.u), Float(f.v)))
                for dy in 0..<r { for dx in 0..<r {
                    let xx = x + dx, yy = y - dy
                    guard xx >= 0, yy >= 0, xx < W, yy < H else { continue }
                    let o = (yy * W + xx) * 4
                    cutRGBA[o] = cb.x; cutRGBA[o + 1] = cb.y; cutRGBA[o + 2] = cb.z; cutRGBA[o + 3] = 255
                } }
                continue
            }
            layer.beyondCount += 1
            let k = max(0, min(1, (f.s - half) / max(cut.depth - half, 1e-9)))
            var col: SIMD3<Double>
            switch style.colour {
            case .photo:
                if i < C.count { col = SIMD3(Double(C[i].x), Double(C[i].y), Double(C[i].z)) / 255 } else { col = SIMD3(repeating: 0.7) }
            case .depth: col = ramp(1 - k)
            case .height: col = ramp((Double(p.z) - zlo) / max(zhi - zlo, 1e-9))
            case .grey:
                let g = dark ? 0.88 - 0.4 * k : 0.2 + 0.45 * k
                col = SIMD3(repeating: g)
            }
            let a = style.opacity * (1 - 0.7 * k)
            for dy in 0..<r { for dx in 0..<r {
                let xx = x + dx, yy = y - dy
                guard xx >= 0, yy >= 0, xx < W, yy < H else { continue }
                let pi = yy * W + xx
                guard Float(f.s) < zbuf[pi] else { continue }
                zbuf[pi] = Float(f.s)
                hbuf[pi] = p.z
                let o = pi * 4
                // premultiplied alpha
                rgba[o] = UInt8(max(0, min(255, col.x * a * 255)))
                rgba[o + 1] = UInt8(max(0, min(255, col.y * a * 255)))
                rgba[o + 2] = UInt8(max(0, min(255, col.z * a * 255)))
                rgba[o + 3] = UInt8(max(0, min(255, a * 255)))
            } }
        }
        layer.depthBuffer = zbuf
        layer.heightBuffer = hbuf
        layer.beyond = image(rgba, W, H)
        layer.cut = image(cutRGBA, W, H)
        // Keep at most 400,000 cut points (snapping) and trace the outline of the cut.
        if cutPts.count > 400_000 {
            let step = Double(cutPts.count) / 400_000
            cutPts = (0..<400_000).map { cutPts[Int(Double($0) * step)] }
        }
        layer.cutPoints = cutPts
        if outlines && window == nil {
            let cell = max(hi.x - lo.x, hi.y - lo.y) / 900
            layer.outlines = Geometry.outlines(cutPts, cell: cell, close: 3, minCells: 8, simplify: 1.5)
        }
        return layer
    }

    static func image(_ rgba: [UInt8], _ w: Int, _ h: Int) -> CGImage? {
        let data = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Top-down overview of the whole model (highest point per pixel), for drawing section lines.
    static func overview(points P: [SIMD3<Float>], colors C: [SIMD3<UInt8>], maxPixels: Int = 1600, darkPaper: Bool) -> (image: CGImage?, u0: Double, v0: Double, pixel: Double) {
        guard var lo = P.first, var hi = P.first else { return (nil, 0, 0, 1) }
        for p in P { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let pixel = Double(max(hi.x - lo.x, hi.y - lo.y)) / Double(maxPixels)
        let W = Int(Double(hi.x - lo.x) / pixel) + 2, H = Int(Double(hi.y - lo.y) / pixel) + 2
        var top = [Float](repeating: -.infinity, count: W * H)
        var rgba = [UInt8](repeating: 0, count: W * H * 4)
        let zr = max(hi.z - lo.z, 1e-6)
        for (i, p) in P.enumerated() {
            let x = Int(Double(p.x - lo.x) / pixel), y = H - 1 - Int(Double(p.y - lo.y) / pixel)
            guard x >= 0, y >= 0, x < W, y < H else { continue }
            let k = y * W + x
            guard p.z > top[k] else { continue }
            top[k] = p.z
            let shade = Double(0.45 + 0.55 * (p.z - lo.z) / zr)
            var c = SIMD3<Double>(repeating: darkPaper ? 0.8 : 0.35)
            if i < C.count { c = SIMD3(Double(C[i].x), Double(C[i].y), Double(C[i].z)) / 255 }
            c *= shade
            let o = k * 4
            rgba[o] = UInt8(min(255, c.x * 255)); rgba[o + 1] = UInt8(min(255, c.y * 255)); rgba[o + 2] = UInt8(min(255, c.z * 255)); rgba[o + 3] = 255
        }
        let img = image(rgba, W, H)
        return (img, Double(lo.x), Double(lo.y), pixel)
    }
}
