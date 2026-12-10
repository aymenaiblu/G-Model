import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

/// Exports of the current cut: PDF at a drawing scale with a title block, PNG, DXF (in the chosen unit) and SVG.
@MainActor
enum DrawingExport {
    static let papers: [(String, CGSize)] = [("A4 landscape", CGSize(width: 842, height: 595)), ("A3 landscape", CGSize(width: 1191, height: 842)),
                                            ("A2 landscape", CGSize(width: 1684, height: 1191)), ("A1 landscape", CGSize(width: 2384, height: 1684)),
                                            ("Letter landscape", CGSize(width: 792, height: 612)), ("Tabloid landscape", CGSize(width: 1224, height: 792))]
    static let scales = [10, 20, 25, 50, 100, 200, 500, 1000]

    /// The cut rendered again at print resolution.
    static func printLayer(_ s: DrawingState, pixels: Int = 6000, dark: Bool? = nil) -> SectionLayer {
        guard let c = s.cut else { return s.layer }
        var st = s.style
        if let dark { st.darkPaper = dark }
        return Sections.render(points: s.P, colors: s.C, cut: c, style: st, maxPixels: pixels)
    }

    static func pdf(_ s: DrawingState, to url: URL, denominator: Int?, paper: CGSize) throws {
        guard let cut = s.cut else { return }
        var box = CGRect(origin: .zero, size: paper)
        let info: [CFString: Any] = [kCGPDFContextTitle: "\(s.sourceName) — \(cut.name)", kCGPDFContextCreator: "\(AppInfo.name) — \(AppInfo.credit)"]
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary) else { throw GModelError.unsupported("Could not create the PDF.") }
        let layer = printLayer(s, dark: false)          // drawings are printed on white paper
        ctx.beginPDFPage(nil)
        ctx.translateBy(x: 0, y: paper.height)
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let margin: CGFloat = 28, block: CGFloat = 54
        let area = CGRect(x: margin, y: margin, width: paper.width - 2 * margin, height: paper.height - 2 * margin - block)
        let b = layer.bounds
        let bw = max(b.u1 - b.u0, 1e-9), bh = max(b.v1 - b.v0, 1e-9)
        var scale = min(Double(area.width) / bw, Double(area.height) / bh) * 0.9
        var scaleText = "Not to scale (fitted to the page)"
        if let den = denominator, let mpu = s.metresPerUnit {
            scale = mpu * (72 / 0.0254) / Double(den)          // points per drawing unit
            scaleText = "Scale 1:\(den) on \(papers.first { $0.1 == paper }?.0 ?? "this paper")"
            if bw * scale > Double(area.width) || bh * scale > Double(area.height) {
                scaleText += " (drawing larger than the page: clipped)"
            }
        }
        ctx.saveGState()
        ctx.translateBy(x: area.minX, y: area.minY)
        ctx.clip(to: CGRect(origin: .zero, size: area.size))
        let map = DrawingMapping(scale: scale, center: SIMD2((b.u0 + b.u1) / 2, (b.v0 + b.v1) / 2), size: area.size)
        DrawingRenderer.draw(s, layer: layer, detail: nil, ctx: ctx, map: map, print: true, dark: false, hover: nil, snap: nil)
        ctx.restoreGState()
        // Title block
        let ink = NSColor.black
        let tb = CGRect(x: margin, y: paper.height - margin - block + 8, width: paper.width - 2 * margin, height: block - 8)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(tb)
        ctx.setStrokeColor(ink.cgColor)
        ctx.setLineWidth(0.8)
        ctx.stroke(tb)
        let df = DateFormatter()
        df.dateStyle = .medium
        DrawingRenderer.text("\(s.sourceName) — \(cut.name)", at: CGPoint(x: tb.minX + 10, y: tb.minY + 14), size: 13, color: ink, align: .left, bold: true, ctx: ctx)
        let what = cut.kind == .plan ? "Plan cut at \(s.level(cut.height)); below the cut shown faded to \(s.length(cut.depth))"
                                     : "Section \(cut.name), \(s.length(cut.length)) long; beyond shown faded to \(s.length(cut.depth))"
        DrawingRenderer.text(what, at: CGPoint(x: tb.minX + 10, y: tb.minY + 32), size: 9, color: ink, align: .left, ctx: ctx)
        DrawingRenderer.text(scaleText + " · units: " + (s.isMetric ? s.unit.rawValue : "model units (not scaled)"),
                             at: CGPoint(x: tb.midX + 40, y: tb.minY + 14), size: 9, color: ink, align: .left, ctx: ctx)
        DrawingRenderer.text("\(df.string(from: Date())) · \(AppInfo.name) · \(AppInfo.credit)", at: CGPoint(x: tb.midX + 40, y: tb.minY + 32),
                             size: 9, color: ink, align: .left, ctx: ctx)
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        ctx.closePDF()
    }

    static func png(_ s: DrawingState, to url: URL, width: Int = 4000) throws {
        let layer = printLayer(s)
        let b = layer.bounds
        let bw = max(b.u1 - b.u0, 1e-9), bh = max(b.v1 - b.v0, 1e-9)
        let W = width, H = min(12_000, max(200, Int(Double(width) * bh / bw) + 160))
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw GModelError.unsupported("Could not create the image.")
        }
        ctx.translateBy(x: 0, y: CGFloat(H))
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let size = CGSize(width: W, height: H)
        let scale = min(Double(W) / bw, Double(H) / bh) * 0.9
        let map = DrawingMapping(scale: scale, center: SIMD2((b.u0 + b.u1) / 2, (b.v0 + b.v1) / 2), size: size)
        let old = s.textSize
        s.textSize = old * Double(W) / 1400          // keep text legible at full size
        DrawingRenderer.draw(s, layer: layer, detail: nil, ctx: ctx, map: map, print: true, hover: nil, snap: nil)
        s.textSize = old
        NSGraphicsContext.restoreGraphicsState()
        guard let img = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw GModelError.unsupported("Could not write the image.")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw GModelError.unsupported("Could not write the image.") }
    }

    // MARK: DXF (R12) in the chosen unit

    static func dxf(_ s: DrawingState) -> String {
        guard let cut = s.cut else { return "" }
        let k = s.isMetric ? (s.metresPerUnit ?? 1) * s.unit.perMetre : 1
        let off = cut.kind == .plan ? s.planOffset : SIMD2<Double>(0, 0)
        let b = s.layer.bounds
        let th = max(b.u1 - b.u0, b.v1 - b.v0) * k * 0.012        // text height
        func f(_ v: Double) -> String { String(format: "%.4f", v) }
        var out = ["0", "SECTION", "2", "HEADER", "9", "$ACADVER", "1", "AC1009", "9", "$INSUNITS", "70", "\(s.isMetric ? s.unit.dxfCode : 0)", "0", "ENDSEC",
                   "0", "SECTION", "2", "TABLES", "0", "TABLE", "2", "LAYER", "70", "6"]
        for (name, colour) in [("CUT", 1), ("BEYOND", 8), ("SECTION_LINES", 1), ("DIMENSIONS", 3), ("LEVELS", 5), ("NOTES", 7)] {
            out += ["0", "LAYER", "2", name, "70", "0", "62", "\(colour)", "6", "CONTINUOUS"]
        }
        out += ["0", "ENDTAB", "0", "ENDSEC", "0", "SECTION", "2", "ENTITIES"]
        func X(_ v: Double) -> String { f((v + off.x) * k) }
        func Y(_ v: Double) -> String { f((v + off.y) * k) }
        func line(_ a: SIMD2<Double>, _ c: SIMD2<Double>, _ layer: String) {
            out += ["0", "LINE", "8", layer, "10", X(a.x), "20", Y(a.y), "30", "0", "11", X(c.x), "21", Y(c.y), "31", "0"]
        }
        func text(_ str: String, _ p: SIMD2<Double>, _ layer: String, angle: Double = 0, h: Double? = nil) {
            out += ["0", "TEXT", "8", layer, "10", X(p.x), "20", Y(p.y), "30", "0", "40", f(h ?? th), "1", str, "50", f(angle * 180 / .pi)]
        }
        for pl in s.layer.outlines where pl.points.count > 1 {
            out += ["0", "POLYLINE", "8", "CUT", "66", "1", "70", pl.closed ? "1" : "0", "10", "0", "20", "0", "30", "0"]
            for q in pl.points { out += ["0", "VERTEX", "8", "CUT", "10", X(q.x), "20", Y(q.y), "30", "0"] }
            out += ["0", "SEQEND", "8", "CUT"]
        }
        // A sample of what lies beyond, as points (for reference when tracing)
        let beyond = s.P.isEmpty ? [] : beyondSample(s, cut: cut, max: 60_000)
        for q in beyond { out += ["0", "POINT", "8", "BEYOND", "10", X(q.x), "20", Y(q.y), "30", "0"] }
        if cut.kind == .plan {
            for sc in s.cuts where sc.kind == .section {
                line(sc.A, sc.B, "SECTION_LINES")
                let L = String(sc.name.prefix(1))
                text(L, sc.A, "SECTION_LINES")
                text(L + "'", sc.B, "SECTION_LINES")
            }
        }
        let tick = th / k * 0.5
        for a in cut.annotations {
            switch a.kind {
            case .dimension, .horizontal, .vertical:
                guard a.p.count == 2 else { continue }
                let p1 = a.p[0], p2 = a.p[1]
                var d1: SIMD2<Double>, d2: SIMD2<Double>, value: Double
                if a.kind == .dimension {
                    let L = max(simd_length(p2 - p1), 1e-12), dir = (p2 - p1) / L, n = SIMD2(-dir.y, dir.x)
                    d1 = p1 + n * a.offset; d2 = p2 + n * a.offset; value = L
                } else if a.kind == .horizontal {
                    let y = max(p1.y, p2.y) + a.offset; d1 = SIMD2(p1.x, y); d2 = SIMD2(p2.x, y); value = abs(p2.x - p1.x)
                } else {
                    let x = max(p1.x, p2.x) + a.offset; d1 = SIMD2(x, p1.y); d2 = SIMD2(x, p2.y); value = abs(p2.y - p1.y)
                }
                line(p1, d1, "DIMENSIONS"); line(p2, d2, "DIMENSIONS"); line(d1, d2, "DIMENSIONS")
                let dir = simd_normalize(d2 - d1 + SIMD2(1e-12, 0))
                for q in [d1, d2] { line(q - (dir + SIMD2(-dir.y, dir.x)) * tick, q + (dir + SIMD2(-dir.y, dir.x)) * tick, "DIMENSIONS") }
                var ang = atan2(dir.y, dir.x)
                if ang > .pi / 2 { ang -= .pi } else if ang < -.pi / 2 { ang += .pi }
                text(s.length(value), (d1 + d2) / 2 + SIMD2(-sin(ang), cos(ang)) * (tick * 1.5), "DIMENSIONS", angle: ang)
            case .level:
                guard let q = a.p.first else { continue }
                let z = cut.kind == .plan ? a.offset : q.y
                line(q, q + SIMD2(-tick, tick * 1.6), "LEVELS"); line(q, q + SIMD2(tick, tick * 1.6), "LEVELS")
                line(q + SIMD2(-tick, tick * 1.6), q + SIMD2(tick * 12, tick * 1.6), "LEVELS")
                text(s.level(z), q + SIMD2(tick * 1.5, tick * 2.2), "LEVELS")
            case .text:
                guard let q = a.p.first else { continue }
                text(a.text, q, "NOTES")
            }
        }
        out += ["0", "ENDSEC", "0", "EOF"]
        return out.joined(separator: "\n") + "\n"
    }

    /// Drawing coordinates of up to `max` points beyond the cut.
    static func beyondSample(_ s: DrawingState, cut: CutDefinition, max n: Int) -> [SIMD2<Double>] {
        let (e, nv) = cut.axes
        var out: [SIMD2<Double>] = []
        let half = cut.thickness / 2
        let step = Swift.max(1, s.P.count / (n * 4))
        var i = 0
        while i < s.P.count && out.count < n {
            let f = Sections.frame(s.P[i], cut, e: e, n: nv)
            if f.inside && f.s > half && f.s <= cut.depth { out.append(SIMD2(f.u, f.v)) }
            i += step
        }
        return out
    }

    // MARK: SVG (vectors, with the point layers embedded as images)

    static func svg(_ s: DrawingState) -> String {
        guard let cut = s.cut else { return "" }
        let L = s.layer
        let k = s.isMetric ? (s.metresPerUnit ?? 1) * 1000 : 1000     // SVG user units: millimetres
        let b = L.bounds
        let W = (b.u1 - b.u0) * k, H = (b.v1 - b.v0) * k
        func X(_ u: Double) -> String { String(format: "%.2f", (u - b.u0) * k) }
        func Y(_ v: Double) -> String { String(format: "%.2f", (b.v1 - v) * k) }
        let col = DrawingRenderer.colours(s)
        func hex(_ c: NSColor) -> String {
            let r = c.usingColorSpace(.deviceRGB) ?? c
            return String(format: "#%02X%02X%02X", Int(r.redComponent * 255), Int(r.greenComponent * 255), Int(r.blueComponent * 255))
        }
        var o = "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox=\"0 0 \(String(format: "%.2f", W)) \(String(format: "%.2f", H))\" width=\"\(String(format: "%.1f", W))mm\" height=\"\(String(format: "%.1f", H))mm\">\n"
        o += "<title>\(s.sourceName) — \(cut.name) · \(AppInfo.name) · \(AppInfo.credit)</title>\n"
        o += "<rect width=\"100%\" height=\"100%\" fill=\"\(hex(col.paper))\"/>\n"
        func embed(_ img: CGImage?, _ id: String) {
            guard let img, let data = pngData(img) else { return }
            let x = (L.u0 - b.u0) * k, y = (b.v1 - (L.v0 + Double(L.height) * L.pixel)) * k
            o += "<image id=\"\(id)\" x=\"\(String(format: "%.2f", x))\" y=\"\(String(format: "%.2f", y))\" width=\"\(String(format: "%.2f", Double(L.width) * L.pixel * k))\" height=\"\(String(format: "%.2f", Double(L.height) * L.pixel * k))\" xlink:href=\"data:image/png;base64,\(data.base64EncodedString())\"/>\n"
        }
        if s.showBeyond { embed(L.beyond, "beyond") }
        if s.showCutPoints { embed(L.cut, "cut-points") }
        o += "<g id=\"cut\" fill=\"none\" stroke=\"\(hex(col.cut))\" stroke-width=\"\(String(format: "%.2f", max(W, H) / 800))\">\n"
        for pl in L.outlines where pl.points.count > 1 {
            o += "<path d=\"M" + pl.points.map { "\(X($0.x)) \(Y($0.y))" }.joined(separator: " L") + (pl.closed ? " Z" : "") + "\"/>\n"
        }
        o += "</g>\n<g id=\"annotations\" fill=\"\(hex(col.ink))\" stroke=\"\(hex(col.ink))\" font-family=\"Helvetica\" font-size=\"\(String(format: "%.1f", max(W, H) / 60))\" stroke-width=\"\(String(format: "%.2f", max(W, H) / 1500))\">\n"
        for a in cut.annotations {
            if a.kind == .text, let q = a.p.first {
                o += "<text x=\"\(X(q.x))\" y=\"\(Y(q.y))\" stroke=\"none\">\(ReportDocument.esc(a.text))</text>\n"
            } else if a.kind == .level, let q = a.p.first {
                o += "<text x=\"\(X(q.x))\" y=\"\(Y(q.y))\" stroke=\"none\">▽ \(s.level(cut.kind == .plan ? a.offset : q.y))</text>\n"
            } else if a.p.count == 2 {
                let p1 = a.p[0], p2 = a.p[1]
                o += "<line x1=\"\(X(p1.x))\" y1=\"\(Y(p1.y))\" x2=\"\(X(p2.x))\" y2=\"\(Y(p2.y))\"/>\n"
                let v = a.kind == .dimension ? simd_length(p2 - p1) : (a.kind == .horizontal ? abs(p2.x - p1.x) : abs(p2.y - p1.y))
                let mid = (p1 + p2) / 2
                o += "<text x=\"\(X(mid.x))\" y=\"\(Y(mid.y))\" stroke=\"none\" text-anchor=\"middle\">\(s.length(v))</text>\n"
            }
        }
        o += "</g>\n</svg>\n"
        return o
    }

    static func pngData(_ img: CGImage) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }
}
