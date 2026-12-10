import SwiftUI
import AppKit
import simd

/// Drawing (u, v) ↔ view (points, y down).
struct DrawingMapping {
    var scale: Double
    var center: SIMD2<Double>
    var size: CGSize
    func view(_ p: SIMD2<Double>) -> CGPoint {
        CGPoint(x: Double(size.width) / 2 + (p.x - center.x) * scale, y: Double(size.height) / 2 - (p.y - center.y) * scale)
    }
    func drawing(_ q: CGPoint) -> SIMD2<Double> {
        SIMD2(center.x + (Double(q.x) - Double(size.width) / 2) / scale, center.y - (Double(q.y) - Double(size.height) / 2) / scale)
    }
    var visible: (u0: Double, v0: Double, u1: Double, v1: Double) {
        let a = drawing(.zero), b = drawing(CGPoint(x: size.width, y: size.height))
        return (min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
    }
}

final class DrawingNSView: NSView {
    weak var controller: DrawingCanvasController?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        MainActor.assumeIsolated { controller?.draw(ctx, size: bounds.size) }
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated { controller?.mouseDown(p, clicks: e.clickCount) }
    }
    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated { controller?.mouseDragged(p) }
    }
    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated { controller?.mouseUp(p) }
    }
    override func rightMouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated { controller?.beginPan(p) }
    }
    override func rightMouseDragged(with e: NSEvent) { mouseDragged(with: e) }
    override func rightMouseUp(with e: NSEvent) { mouseUp(with: e) }
    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated { controller?.hover(p) }
    }
    override func mouseExited(with e: NSEvent) { MainActor.assumeIsolated { controller?.hover(nil) } }
    override func scrollWheel(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated {
            if e.hasPreciseScrollingDeltas && !e.modifierFlags.contains(.command) {
                controller?.pan(dx: Double(e.scrollingDeltaX), dy: Double(e.scrollingDeltaY))
            } else {
                let d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1
                controller?.zoom(by: exp(Double(d)), about: p)
            }
        }
    }
    override func magnify(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        MainActor.assumeIsolated { controller?.zoom(by: 1 + Double(e.magnification), about: p) }
    }
    override func keyDown(with e: NSEvent) {
        let handled: Bool = MainActor.assumeIsolated {
            switch e.keyCode {
            case 51, 117: controller?.state?.deleteSelected(); return true                     // delete, forward delete
            case 53: controller?.state?.pending = []; controller?.redraw(); return true        // escape
            default: return false
            }
        }
        if !handled { super.keyDown(with: e) }
    }
}

/// Owns the canvas view: navigation, hit testing and drawing of the current cut.
@MainActor
final class DrawingCanvasController {
    weak var state: DrawingState?
    let view = DrawingNSView()
    var scale = 1.0
    var fitScale = 1.0
    var center = SIMD2<Double>(0, 0)
    private var hoverPoint: SIMD2<Double>?
    private var hoverSnap: SIMD2<Double>?
    private enum Drag { case pan(CGPoint, SIMD2<Double>), annotation(UUID, DrawingAnnotation, SIMD2<Double>), none }
    private var drag: Drag = .none
    private var downPoint: CGPoint?
    private var moved = false
    private var lastCursor = Date.distantPast

    init() { view.controller = self }

    var mapping: DrawingMapping { DrawingMapping(scale: scale, center: center, size: view.bounds.size) }
    func redraw() { view.needsDisplay = true }

    func fit() {
        guard let s = state else { return }
        let b = s.layer.bounds
        let w = max(b.u1 - b.u0, 1e-6), h = max(b.v1 - b.v0, 1e-6)
        let size = view.bounds.size
        guard size.width > 10, size.height > 10 else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                self?.fit()
            }
            return
        }
        scale = min(Double(size.width) / w, Double(size.height) / h) * 0.86
        fitScale = scale
        center = SIMD2((b.u0 + b.u1) / 2, (b.v0 + b.v1) / 2)
        s.detail = nil
        redraw()
        s.objectWillChange.send()
    }

    func zoom(by f: Double, about p: CGPoint) {
        let before = mapping.drawing(p)
        scale = max(fitScale * 0.05, min(fitScale * 400, scale * f))
        let after = mapping.drawing(p)
        center += before - after
        viewChanged()
    }

    func zoomCentered(_ f: Double) { zoom(by: f, about: CGPoint(x: view.bounds.midX, y: view.bounds.midY)) }

    func pan(dx: Double, dy: Double) {
        center += SIMD2(-dx / scale, dy / scale)
        viewChanged()
    }

    private func viewChanged() {
        redraw()
        state?.objectWillChange.send()
        refreshDetail()
    }

    /// Asks for a sharper render of the visible part when zoomed in past the base image's resolution.
    func refreshDetail() {
        guard let s = state else { return }
        // Re-render the visible part when the base image is coarser than about 1.5 screen points per pixel.
        if s.layer.pixel * scale > 1.5 {
            let sz = view.bounds.size
            s.requestDetail(window: mapping.visible, pixels: Int(max(sz.width, sz.height) * 2))
        } else if s.detail != nil {
            s.detail = nil
        }
    }

    // MARK: Mouse

    func beginPan(_ p: CGPoint) {
        drag = .pan(p, center)
        downPoint = p
        moved = false
    }

    func mouseDown(_ p: CGPoint, clicks: Int) {
        guard let s = state else { return }
        downPoint = p
        moved = false
        if s.tool == .select {
            if let id = hitAnnotation(p), let a = s.annotation(id) {
                s.selected = id
                drag = .annotation(id, a, mapping.drawing(p))
            } else {
                s.selected = nil
                if clicks == 2, s.cut?.kind == .plan, let cut = hitSectionLine(p) { s.select(cut); return }
                drag = .pan(p, center)
            }
        } else {
            drag = .none
        }
    }

    func mouseDragged(_ p: CGPoint) {
        guard let s = state else { return }
        if let d = downPoint, hypot(p.x - d.x, p.y - d.y) > 3 { moved = true }
        switch drag {
        case .pan(let start, let c0):
            center = c0 + SIMD2(-Double(p.x - start.x) / scale, Double(p.y - start.y) / scale)
            redraw()
        case .annotation(let id, let a0, let start):
            let q = mapping.drawing(p)
            let dlt = q - start
            s.updateAnnotation(id) { a in
                switch a.kind {
                case .text, .level:
                    a.points = a0.points.map { [$0[0] + dlt.x, $0[1] + dlt.y] }
                case .dimension:
                    let pp = a0.p
                    let dir = simd_normalize(pp[1] - pp[0]), nrm = SIMD2(-dir.y, dir.x)
                    a.offset = simd_dot(q - pp[0], nrm)
                case .horizontal:
                    a.offset = q.y - max(a0.p[0].y, a0.p[1].y)
                case .vertical:
                    a.offset = q.x - max(a0.p[0].x, a0.p[1].x)
                }
            }
        case .none:
            break
        }
        hover(p)
    }

    func mouseUp(_ p: CGPoint) {
        guard let s = state else { return }
        if case .pan = drag, moved { viewChanged() }
        if case .annotation = drag { s.save() }
        let start = downPoint
        drag = .none
        guard s.tool != .select else { return }
        let q = mapping.drawing(p)
        let twoPoint: Set<DrawTool> = [.sectionLine, .dimension, .horizontal, .vertical, .calibrate]
        if !moved {
            s.click(s.snapped(q, radius: 9 / scale) ?? q)
        } else if let start, twoPoint.contains(s.tool), s.pending.isEmpty {
            // Click-and-drag draws the line from where the drag started to where it ended.
            let q0 = mapping.drawing(start)
            s.click(s.snapped(q0, radius: 9 / scale) ?? q0)
            s.click(s.snapped(q, radius: 9 / scale) ?? q)
        }
    }

    func hover(_ p: CGPoint?) {
        guard let s = state else { return }
        if let p {
            let q = mapping.drawing(p)
            hoverPoint = q
            hoverSnap = s.tool != .select ? s.snapped(q, radius: 9 / scale) : nil
            // The status bar coordinates are refreshed at most 20 times a second.
            if Date().timeIntervalSince(lastCursor) > 0.05 {
                lastCursor = Date()
                s.cursor = hoverSnap ?? q
            }
        } else {
            hoverPoint = nil
            hoverSnap = nil
            s.cursor = nil
        }
        redraw()
    }

    // MARK: Hit testing

    private func dist(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let ab = SIMD2(Double(b.x - a.x), Double(b.y - a.y)), ap = SIMD2(Double(p.x - a.x), Double(p.y - a.y))
        let t = max(0, min(1, simd_dot(ap, ab) / max(simd_length_squared(ab), 1e-12)))
        return simd_length(ap - t * ab)
    }

    func hitAnnotation(_ p: CGPoint) -> UUID? {
        guard let s = state, let c = s.cut else { return nil }
        var best: (UUID, Double)?
        for a in c.annotations {
            let g = DrawingRenderer.dimensionGeometry(a, mapping)
            var d = Double.greatestFiniteMagnitude
            if let g { d = min(dist(p, g.q1, g.q2), hypot(Double(p.x - g.text.x), Double(p.y - g.text.y))) }
            else if let q = a.p.first {
                let v = mapping.view(q)
                d = hypot(Double(p.x - v.x), Double(p.y - v.y))
                if a.kind == .text { d = min(d, abs(Double(p.y - v.y)) < 14 && p.x >= v.x - 4 && p.x <= v.x + 260 ? 0 : d) }
                if a.kind == .level { d = min(d, abs(Double(p.y - v.y + 10)) < 12 && p.x >= v.x - 8 && p.x <= v.x + 110 ? 0 : d) }
            }
            if d < 9, d < (best?.1 ?? .greatestFiniteMagnitude) { best = (a.id, d) }
        }
        return best?.0
    }

    func hitSectionLine(_ p: CGPoint) -> UUID? {
        guard let s = state else { return nil }
        for c in s.cuts where c.kind == .section {
            if dist(p, mapping.view(c.A), mapping.view(c.B)) < 8 { return c.id }
        }
        return nil
    }

    // MARK: Drawing

    func draw(_ ctx: CGContext, size: CGSize) {
        guard let s = state else { return }
        let m = DrawingMapping(scale: scale, center: center, size: size)
        DrawingRenderer.draw(s, layer: s.layer, detail: s.detail, ctx: ctx, map: m, print: false, hover: hoverPoint, snap: hoverSnap)
    }
}

/// Draws a cut, shared by the screen, PDF and PNG.
@MainActor
enum DrawingRenderer {
    struct DimGeometry { var q1: CGPoint; var q2: CGPoint; var e1: CGPoint; var e2: CGPoint; var text: CGPoint; var angle: CGFloat; var value: Double }

    static func colours(_ s: DrawingState, dark: Bool? = nil) -> (paper: NSColor, ink: NSColor, faint: NSColor, accent: NSColor, cut: NSColor) {
        if dark ?? s.style.darkPaper {
            let c = s.style.cutRGB
            return (NSColor(calibratedRed: 0.07, green: 0.075, blue: 0.085, alpha: 1), NSColor(calibratedWhite: 0.92, alpha: 1),
                    NSColor(calibratedWhite: 1, alpha: 0.10), NSColor(calibratedRed: 0.35, green: 0.8, blue: 1, alpha: 1),
                    NSColor(calibratedRed: c.x, green: c.y, blue: c.z, alpha: 1))
        }
        return (.white, NSColor(calibratedWhite: 0.08, alpha: 1), NSColor(calibratedWhite: 0, alpha: 0.08),
                NSColor(calibratedRed: 0.0, green: 0.45, blue: 0.8, alpha: 1), .black)
    }

    /// Geometry of a dimension in view space (nil for levels and notes).
    static func dimensionGeometry(_ a: DrawingAnnotation, _ m: DrawingMapping) -> DimGeometry? {
        guard a.p.count == 2 else { return nil }
        let p1 = a.p[0], p2 = a.p[1]
        var d1: SIMD2<Double>, d2: SIMD2<Double>, value: Double
        switch a.kind {
        case .dimension:
            let len = simd_length(p2 - p1)
            guard len > 1e-12 else { return nil }
            let dir = (p2 - p1) / len, nrm = SIMD2(-dir.y, dir.x)
            d1 = p1 + nrm * a.offset; d2 = p2 + nrm * a.offset; value = len
        case .horizontal:
            let y = max(p1.y, p2.y) + a.offset
            d1 = SIMD2(p1.x, y); d2 = SIMD2(p2.x, y); value = abs(p2.x - p1.x)
        case .vertical:
            let x = max(p1.x, p2.x) + a.offset
            d1 = SIMD2(x, p1.y); d2 = SIMD2(x, p2.y); value = abs(p2.y - p1.y)
        default:
            return nil
        }
        let q1 = m.view(d1), q2 = m.view(d2)
        var ang = atan2(q2.y - q1.y, q2.x - q1.x)
        if ang > .pi / 2 { ang -= .pi } else if ang < -.pi / 2 { ang += .pi }
        let mid = CGPoint(x: (q1.x + q2.x) / 2, y: (q1.y + q2.y) / 2)
        // text sits just above the dimension line (screen-up side of the rotated baseline)
        let up = CGPoint(x: sin(ang), y: -cos(ang))
        return DimGeometry(q1: q1, q2: q2, e1: m.view(p1), e2: m.view(p2),
                           text: CGPoint(x: mid.x + up.x * 7, y: mid.y + up.y * 7), angle: ang, value: value)
    }

    static func text(_ str: String, at p: CGPoint, size: CGFloat, color: NSColor, angle: CGFloat = 0, align: NSTextAlignment = .center,
                     bold: Bool = false, plate: NSColor? = nil, ctx: CGContext) {
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        let a = NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: color])
        let sz = a.size()
        ctx.saveGState()
        ctx.translateBy(x: p.x, y: p.y)
        if angle != 0 { ctx.rotate(by: angle) }
        let x: CGFloat = align == .center ? -sz.width / 2 : (align == .right ? -sz.width : 0)
        let r = CGRect(x: x, y: -sz.height / 2, width: sz.width, height: sz.height)
        if let plate {
            ctx.setFillColor(plate.cgColor)
            ctx.fill(r.insetBy(dx: -3, dy: -1))
        }
        a.draw(at: CGPoint(x: r.minX, y: r.minY))
        ctx.restoreGState()
    }

    static func image(_ img: CGImage, layer l: SectionLayer, _ m: DrawingMapping, ctx: CGContext, smooth: Bool) {
        let tl = m.view(SIMD2(l.u0, l.v0 + Double(l.height) * l.pixel))
        let w = Double(l.width) * l.pixel * m.scale, h = Double(l.height) * l.pixel * m.scale
        ctx.saveGState()
        ctx.interpolationQuality = smooth ? .medium : .none
        ctx.translateBy(x: tl.x, y: tl.y + CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()
    }

    /// A round step (1, 2 or 5 × 10ⁿ drawing units) close to `target` drawing units.
    static func niceStep(_ target: Double, metresPerUnit: Double?) -> Double {
        let mpu = metresPerUnit ?? 1
        let t = target * mpu
        let p = pow(10, floor(log10(max(t, 1e-12))))
        let s = [1.0, 2.0, 5.0, 10.0].map { $0 * p }.first { $0 >= t } ?? p * 10
        return s / mpu
    }

    static func draw(_ s: DrawingState, layer: SectionLayer, detail: SectionLayer?, ctx: CGContext, map m: DrawingMapping, print: Bool,
                     dark: Bool? = nil, hover: SIMD2<Double>?, snap: SIMD2<Double>?) {
        let col = colours(s, dark: dark)
        let size = m.size
        ctx.setFillColor(col.paper.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        guard let cut = s.cut else {
            text(s.loading ? "Loading…" : "Open a point cloud or mesh, or send the model from the Model tab.", at: CGPoint(x: size.width / 2, y: size.height / 2),
                 size: 13, color: col.ink.withAlphaComponent(0.6), ctx: ctx)
            return
        }
        if s.layerCut?.id != cut.id {
            text("Preparing \(cut.kind == .plan ? cut.name : "section " + cut.name)…", at: CGPoint(x: size.width / 2, y: size.height / 2),
                 size: 13, color: col.ink.withAlphaComponent(0.6), ctx: ctx)
            return
        }
        let vis = m.visible
        let ts = CGFloat(s.textSize)

        // Grid
        if s.showGrid {
            let step = niceStep(80 / m.scale, metresPerUnit: s.metresPerUnit)
            ctx.setStrokeColor(col.faint.cgColor)
            ctx.setLineWidth(0.5)
            var u = floor(vis.u0 / step) * step
            while u <= vis.u1 { let a = m.view(SIMD2(u, vis.v0)), b = m.view(SIMD2(u, vis.v1)); ctx.move(to: a); ctx.addLine(to: b); u += step }
            var v = floor(vis.v0 / step) * step
            while v <= vis.v1 { let a = m.view(SIMD2(vis.u0, v)), b = m.view(SIMD2(vis.u1, v)); ctx.move(to: a); ctx.addLine(to: b); v += step }
            ctx.strokePath()
        }

        // Point layers (base, then the sharper window when zoomed in)
        // The sharper window replaces the base image where it covers it (the faded layer is translucent, so
        // drawing both would double its opacity there).
        let smooth = layer.pixel * m.scale < 1
        ctx.saveGState()
        if let d = detail {
            let tl = m.view(SIMD2(d.u0, d.v0 + Double(d.height) * d.pixel))
            let r = CGRect(x: tl.x, y: tl.y, width: Double(d.width) * d.pixel * m.scale, height: Double(d.height) * d.pixel * m.scale)
            ctx.addRect(CGRect(origin: .zero, size: size).union(r))
            ctx.addRect(r)
            ctx.clip(using: .evenOdd)
        }
        if s.showBeyond, let img = layer.beyond { image(img, layer: layer, m, ctx: ctx, smooth: smooth) }
        if s.showCutPoints, let img = layer.cut { image(img, layer: layer, m, ctx: ctx, smooth: smooth) }
        ctx.restoreGState()
        if let d = detail {
            if s.showBeyond, let img = d.beyond { image(img, layer: d, m, ctx: ctx, smooth: true) }
            if s.showCutPoints, let img = d.cut { image(img, layer: d, m, ctx: ctx, smooth: true) }
        }

        // Outline of the cut
        if s.showOutline {
            ctx.setStrokeColor(col.cut.cgColor)
            ctx.setLineWidth(print ? 1.4 : 1.8)
            ctx.setLineJoin(.round)
            for pl in layer.outlines where pl.points.count > 1 {
                ctx.move(to: m.view(pl.points[0]))
                for q in pl.points.dropFirst() { ctx.addLine(to: m.view(q)) }
                if pl.closed { ctx.closePath() }
            }
            ctx.strokePath()
        }

        // Section lines on plans (A–A′ with viewing direction and depth)
        if cut.kind == .plan {
            for sc in s.cuts where sc.kind == .section {
                let a = m.view(sc.A), b = m.view(sc.B)
                let (e, n) = sc.axes
                let a2 = m.view(sc.A + n * sc.depth), b2 = m.view(sc.B + n * sc.depth)
                ctx.setStrokeColor(col.cut.withAlphaComponent(0.55).cgColor)
                ctx.setLineWidth(1)
                ctx.setLineDash(phase: 0, lengths: [5, 4])
                ctx.move(to: a); ctx.addLine(to: a2); ctx.addLine(to: b2); ctx.addLine(to: b)
                ctx.strokePath()
                ctx.setLineDash(phase: 0, lengths: [])
                ctx.setStrokeColor(col.cut.cgColor)
                ctx.setLineWidth(2)
                ctx.move(to: a); ctx.addLine(to: b)
                ctx.strokePath()
                let letter = String(sc.name.prefix(1))
                for (pt, lab) in [(a, letter), (b, letter + "′")] {
                    ctx.setFillColor(col.cut.cgColor)
                    ctx.fillEllipse(in: CGRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
                    // arrow towards the viewing direction
                    let tip = m.view((pt == a ? sc.A : sc.B) + n * (22 / m.scale))
                    ctx.setStrokeColor(col.cut.cgColor)
                    ctx.move(to: pt); ctx.addLine(to: tip); ctx.strokePath()
                    text(lab, at: CGPoint(x: pt.x - CGFloat(e.x) * 14, y: pt.y + CGFloat(e.y) * 14), size: ts + 2, color: col.cut, bold: true, ctx: ctx)
                }
            }
        }

        // Annotations
        for a in cut.annotations {
            let sel = a.id == s.selected
            let ink = sel ? col.accent : col.ink
            ctx.setStrokeColor(ink.cgColor)
            ctx.setFillColor(ink.cgColor)
            ctx.setLineWidth(sel ? 1.4 : 1)
            switch a.kind {
            case .dimension, .horizontal, .vertical:
                guard let g = dimensionGeometry(a, m) else { continue }
                // extension lines (small gap at the object), dimension line, architectural ticks
                for (e0, q) in [(g.e1, g.q1), (g.e2, g.q2)] {
                    let dx = q.x - e0.x, dy = q.y - e0.y, L = max(hypot(dx, dy), 1e-6)
                    if L > 4 {
                        ctx.move(to: CGPoint(x: e0.x + dx / L * 3, y: e0.y + dy / L * 3))
                        ctx.addLine(to: CGPoint(x: q.x + dx / L * 4, y: q.y + dy / L * 4))
                    }
                }
                ctx.move(to: g.q1); ctx.addLine(to: g.q2)
                ctx.strokePath()
                let ux = cos(g.angle), uy = sin(g.angle)
                ctx.setLineWidth(1.6)
                for q in [g.q1, g.q2] {
                    // 45° tick
                    let tx = (ux - uy) * 4, ty = (uy + ux) * 4
                    ctx.move(to: CGPoint(x: q.x - tx, y: q.y - ty)); ctx.addLine(to: CGPoint(x: q.x + tx, y: q.y + ty))
                }
                ctx.strokePath()
                text(s.length(g.value), at: g.text, size: ts, color: ink, angle: g.angle, plate: col.paper.withAlphaComponent(0.75), ctx: ctx)
            case .level:
                guard let q = a.p.first else { continue }
                let v = m.view(q)
                let z = cut.kind == .plan ? a.offset : q.y
                let tri = CGMutablePath()
                tri.move(to: CGPoint(x: v.x, y: v.y)); tri.addLine(to: CGPoint(x: v.x - 6, y: v.y - 9)); tri.addLine(to: CGPoint(x: v.x + 6, y: v.y - 9)); tri.closeSubpath()
                ctx.addPath(tri)
                ctx.strokePath()
                ctx.move(to: CGPoint(x: v.x - 6, y: v.y - 9)); ctx.addLine(to: CGPoint(x: v.x + 70, y: v.y - 9)); ctx.strokePath()
                text(s.level(z), at: CGPoint(x: v.x + 9, y: v.y - 17), size: ts, color: ink, align: .left, plate: col.paper.withAlphaComponent(0.75), ctx: ctx)
            case .text:
                guard let q = a.p.first else { continue }
                let v = m.view(q)
                ctx.fillEllipse(in: CGRect(x: v.x - 2.5, y: v.y - 2.5, width: 5, height: 5))
                text(a.text, at: CGPoint(x: v.x + 7, y: v.y), size: ts + 1, color: ink, align: .left, plate: col.paper.withAlphaComponent(0.8), ctx: ctx)
            }
        }

        // Pending clicks, rubber band and snap marker
        if !print {
            ctx.setStrokeColor(col.accent.cgColor)
            ctx.setFillColor(col.accent.cgColor)
            ctx.setLineWidth(1)
            for p in s.pending { let v = m.view(p); ctx.fillEllipse(in: CGRect(x: v.x - 3, y: v.y - 3, width: 6, height: 6)) }
            if let last = s.pending.last, let h = snap ?? hover {
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.move(to: m.view(last)); ctx.addLine(to: m.view(h)); ctx.strokePath()
                ctx.setLineDash(phase: 0, lengths: [])
                text(s.length(simd_length(h - last)), at: m.view((h + last) / 2), size: ts, color: col.accent, plate: col.paper.withAlphaComponent(0.8), ctx: ctx)
            }
            if let sp = snap {
                let v = m.view(sp)
                ctx.stroke(CGRect(x: v.x - 5, y: v.y - 5, width: 10, height: 10))
            }
            if let cal = s.calibration {
                let a = m.view(cal.0), b = m.view(cal.1)
                ctx.setLineWidth(2)
                ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
            }
        }

        // Rulers for sections: distance from A along the bottom, heights on the left
        if cut.kind == .section {
            let step = niceStep(70 / m.scale, metresPerUnit: s.metresPerUnit)
            let base = m.view(SIMD2(0, layer.bounds.v0)).y + 18
            ctx.setStrokeColor(col.ink.withAlphaComponent(0.5).cgColor)
            ctx.setLineWidth(0.8)
            var u = 0.0
            while u <= cut.length + 1e-9 {
                let p = m.view(SIMD2(u, layer.bounds.v0))
                ctx.move(to: CGPoint(x: p.x, y: base - 4)); ctx.addLine(to: CGPoint(x: p.x, y: base + 4)); ctx.strokePath()
                text(s.length(u).replacingOccurrences(of: " \(s.unit.rawValue)", with: ""), at: CGPoint(x: p.x, y: base + 12), size: ts - 2,
                     color: col.ink.withAlphaComponent(0.7), ctx: ctx)
                u += step
            }
            let a0 = m.view(SIMD2(0, layer.bounds.v0)), a1 = m.view(SIMD2(cut.length, layer.bounds.v0))
            ctx.move(to: CGPoint(x: a0.x, y: base)); ctx.addLine(to: CGPoint(x: a1.x, y: base))
            ctx.strokePath()
            let letter = String(cut.name.prefix(1))
            text(letter, at: CGPoint(x: a0.x, y: base + 28), size: ts + 2, color: col.cut, bold: true, ctx: ctx)
            text(letter + "′", at: CGPoint(x: a1.x, y: base + 28), size: ts + 2, color: col.cut, bold: true, ctx: ctx)
            text("distance from \(letter)" + (s.isMetric ? " (\(s.unit.rawValue))" : ""), at: CGPoint(x: (a0.x + a1.x) / 2, y: base + 28),
                 size: ts - 2, color: col.ink.withAlphaComponent(0.6), ctx: ctx)
            // heights
            let left = a0.x - 14
            var v = ceil(layer.bounds.v0 / step) * step
            while v <= layer.bounds.v1 {
                let p = m.view(SIMD2(0, v))
                ctx.move(to: CGPoint(x: left - 4, y: p.y)); ctx.addLine(to: CGPoint(x: left + 4, y: p.y)); ctx.strokePath()
                text(s.level(v), at: CGPoint(x: left - 8, y: p.y), size: ts - 2, color: col.ink.withAlphaComponent(0.7), align: .right, ctx: ctx)
                v += step
            }
            ctx.strokePath()
        }

        // Scale bar (bottom left) and title (top left)
        if s.isMetric || !print {
            let target = 120 / m.scale
            let L = niceStep(target, metresPerUnit: s.metresPerUnit)
            let x0: CGFloat = 20, y0 = size.height - 22
            let w = CGFloat(L * m.scale)
            ctx.setFillColor(col.ink.cgColor)
            for k in 0..<4 where k % 2 == 0 { ctx.fill(CGRect(x: x0 + w / 4 * CGFloat(k), y: y0 - 4, width: w / 4, height: 4)) }
            ctx.setStrokeColor(col.ink.cgColor)
            ctx.setLineWidth(0.8)
            ctx.stroke(CGRect(x: x0, y: y0 - 4, width: w, height: 4))
            text("0", at: CGPoint(x: x0, y: y0 - 13), size: ts - 2, color: col.ink, ctx: ctx)
            text(s.length(L), at: CGPoint(x: x0 + w, y: y0 - 13), size: ts - 2, color: col.ink, ctx: ctx)
        }
        if cut.kind == .section, s.showKeyPlan, let ov = s.overview, let img = ov.image {
            keyPlan(img, ov: ov, cut: cut, size: size, col: col, print: print, ctx: ctx)
        }
        if !print {
            let desc = cut.kind == .plan ? "\(cut.name) · below the cut to \(s.length(cut.depth))"
                                        : "Section \(cut.name) · depth \(s.length(cut.depth))"
            text(desc, at: CGPoint(x: 16, y: 18), size: ts, color: col.ink.withAlphaComponent(0.75), align: .left, ctx: ctx)
        }
    }
}

extension DrawingRenderer {
    /// Small plan in the top-right corner of a section, with the section line A–A′ and the viewing direction.
    static func keyPlan(_ img: CGImage, ov: (image: CGImage?, u0: Double, v0: Double, pixel: Double), cut: CutDefinition, size: CGSize,
                        col: (paper: NSColor, ink: NSColor, faint: NSColor, accent: NSColor, cut: NSColor), print: Bool, ctx: CGContext) {
        let wImg = Double(img.width), hImg = Double(img.height)
        let maxW = min(220.0, Double(size.width) * 0.28), maxH = min(170.0, Double(size.height) * 0.3)
        let k = min(maxW / wImg, maxH / hImg)
        let w = wImg * k, h = hImg * k
        let r = CGRect(x: Double(size.width) - w - 14, y: 14, width: w, height: h)
        ctx.saveGState()
        ctx.setFillColor(col.paper.withAlphaComponent(0.92).cgColor)
        ctx.fill(r.insetBy(dx: -6, dy: -6))
        ctx.setStrokeColor(col.ink.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(0.8)
        ctx.stroke(r.insetBy(dx: -6, dy: -6))
        ctx.saveGState()
        ctx.translateBy(x: r.minX, y: r.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()
        // plan (x, y) → inset point (row 0 of the overview is its top, i.e. the largest y)
        let top = ov.v0 + hImg * ov.pixel
        func q(_ p: SIMD2<Double>) -> CGPoint {
            CGPoint(x: r.minX + (p.x - ov.u0) / ov.pixel * k, y: r.minY + (top - p.y) / ov.pixel * k)
        }
        let a = q(cut.A), b = q(cut.B)
        let (_, n) = cut.axes
        ctx.setStrokeColor(col.cut.cgColor)
        ctx.setFillColor(col.cut.cgColor)
        ctx.setLineWidth(1.6)
        ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
        let dir = CGPoint(x: n.x * 10, y: -n.y * 10)
        for p in [a, b] {
            ctx.fillEllipse(in: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
            ctx.move(to: p); ctx.addLine(to: CGPoint(x: p.x + dir.x, y: p.y + dir.y)); ctx.strokePath()
        }
        let L = String(cut.name.prefix(1))
        text(L, at: CGPoint(x: a.x - dir.x, y: a.y - dir.y), size: 10, color: col.cut, bold: true, ctx: ctx)
        text(L + "′", at: CGPoint(x: b.x - dir.x, y: b.y - dir.y), size: 10, color: col.cut, bold: true, ctx: ctx)
        text("Key plan", at: CGPoint(x: r.minX, y: r.maxY + 12), size: 9, color: col.ink.withAlphaComponent(0.6), align: .left, ctx: ctx)
        ctx.restoreGState()
    }
}

struct DrawingCanvasHost: NSViewRepresentable {
    let controller: DrawingCanvasController
    func makeNSView(context: Context) -> DrawingNSView { controller.view }
    func updateNSView(_ v: DrawingNSView, context: Context) {}
}
