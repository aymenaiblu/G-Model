import SwiftUI
import SceneKit
import AppKit
import simd
import Metal

/// World (model) coordinates are Z up; SceneKit is Y up. Scene = (x, z, −y), world = (x, −z, y).
enum Axes {
    static func scene(_ w: SIMD3<Double>) -> SCNVector3 { SCNVector3(CGFloat(w.x), CGFloat(w.z), CGFloat(-w.y)) }
    static func world(_ s: SCNVector3) -> SIMD3<Double> { SIMD3(Double(s.x), Double(-s.z), Double(s.y)) }
}

extension simd_double4x4 {
    init(scn m: SCNMatrix4) {
        self.init(columns: (SIMD4<Double>(Double(m.m11), Double(m.m12), Double(m.m13), Double(m.m14)),
                            SIMD4<Double>(Double(m.m21), Double(m.m22), Double(m.m23), Double(m.m24)),
                            SIMD4<Double>(Double(m.m31), Double(m.m32), Double(m.m33), Double(m.m34)),
                            SIMD4<Double>(Double(m.m41), Double(m.m42), Double(m.m43), Double(m.m44))))
    }
    init(float m: simd_float4x4) {
        self.init(columns: (SIMD4<Double>(m.columns.0), SIMD4<Double>(m.columns.1), SIMD4<Double>(m.columns.2), SIMD4<Double>(m.columns.3)))
    }
}

/// Projects world points to view coordinates (origin bottom-left, in points), as `SCNView.projectPoint` does.
struct Projector {
    var matrix: simd_double4x4         // world → clip
    var size: CGSize
    var flipY: Bool
    var fallback: ((SIMD3<Double>) -> SIMD3<Double>)?    // projectPoint, if the matrix did not match

    /// (x, y, depth) or nil when behind the camera.
    func project(_ p: SIMD3<Double>) -> SIMD3<Double>? {
        if let f = fallback {
            let r = f(p)
            return r.z < 0 || r.z > 1 ? nil : r
        }
        let c = matrix * SIMD4(p.x, p.y, p.z, 1)
        guard c.w > 1e-12 else { return nil }
        let x = (c.x / c.w + 1) / 2 * Double(size.width)
        var y = (c.y / c.w + 1) / 2 * Double(size.height)
        if flipY { y = Double(size.height) - y }
        return SIMD3(x, y, c.z / c.w)
    }
}

enum ViewPreset: String, CaseIterable, Identifiable {
    case top = "Top", bottom = "Bottom", front = "Front", back = "Back", left = "Left", right = "Right", iso = "3D"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .top: return "arrow.down.to.line"
        case .bottom: return "arrow.up.to.line"
        case .front: return "square"
        case .back: return "square.dashed"
        case .left: return "arrow.right.to.line"
        case .right: return "arrow.left.to.line"
        case .iso: return "cube"
        }
    }
    /// Camera direction from the target (world, Z up) and the camera's up vector (world).
    var direction: (eye: SIMD3<Double>, up: SIMD3<Double>) {
        switch self {
        case .top: return (SIMD3(0, 0, 1), SIMD3(0, 1, 0))
        case .bottom: return (SIMD3(0, 0, -1), SIMD3(0, 1, 0))
        case .front: return (SIMD3(0, -1, 0), SIMD3(0, 0, 1))
        case .back: return (SIMD3(0, 1, 0), SIMD3(0, 0, 1))
        case .left: return (SIMD3(-1, 0, 0), SIMD3(0, 0, 1))
        case .right: return (SIMD3(1, 0, 0), SIMD3(0, 0, 1))
        case .iso: return (simd_normalize(SIMD3(1, -1.4, 0.9)), SIMD3(0, 0, 1))
        }
    }
}

/// SCNView that forwards clicks and lasso drags to the controller.
final class ModelSCNView: SCNView {
    weak var controller: ModelSceneController?
    let lassoLayer = LassoOverlay()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if lassoLayer.superview == nil {
            lassoLayer.frame = bounds
            lassoLayer.autoresizingMask = [.width, .height]
            addSubview(lassoLayer)
        }
    }
}

/// Transparent overlay that draws the lasso; it never takes mouse events.
final class LassoOverlay: NSView {
    var points: [CGPoint] = [] { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard points.count > 1 else { return }
        let p = NSBezierPath()
        p.move(to: points[0])
        for q in points.dropFirst() { p.line(to: q) }
        p.close()
        NSColor(calibratedRed: 0.72, green: 0.53, blue: 0.12, alpha: 0.18).setFill()
        p.fill()
        NSColor(calibratedRed: 0.72, green: 0.53, blue: 0.12, alpha: 1).setStroke()
        p.lineWidth = 1.5
        p.setLineDash([6, 4], count: 2, phase: 0)
        p.stroke()
    }
}

/// Owns the SceneKit scene for the Model tab: model geometry (rebuilt only when edits change),
/// placement, axes and grid, crop box, measurement overlays, camera presets and picking.
/// Used only from the main thread (it is driven by WorkspaceState, which is main-actor isolated).
final class ModelSceneController: NSObject {
    let view = ModelSCNView()
    let scene = SCNScene()
    let zUp = SCNNode()          // world (Z up) → SceneKit (Y up)
    let modelNode = SCNNode()
    let axesNode = SCNNode()
    let cropNode = SCNNode()
    let overlayNode = SCNNode()
    let camerasNode = SCNNode()      // child of modelNode: cameras live in the model's own (file) frame
    let lookNode = SCNNode()         // camera used to look through a photo's camera
    let cameraNode = SCNNode()

    var onPick: ((SIMD3<Double>?) -> Void)?
    var onLasso: (([CGPoint]) -> Void)?
    var onCameraPick: ((String) -> Void)?
    private(set) var lookingThrough = false
    private var gridColor = NSColor(calibratedWhite: 1, alpha: 0.18)
    private var gridLabelColor = NSColor(calibratedWhite: 0.8, alpha: 1)
    var lassoEnabled = false {
        didSet {
            view.allowsCameraControl = !lassoEnabled
            pan.isEnabled = lassoEnabled
        }
    }
    private let click = NSClickGestureRecognizer()
    private let pan = NSPanGestureRecognizer()

    private var positionSource: SCNGeometrySource?
    private var otherSources: [SCNGeometrySource] = []
    private var materials: [SCNMaterial] = []
    private var model: ModelData?
    private var radius: Double = 1
    var pointSize: CGFloat = 2 { didSet { applyPointSize() } }
    /// Points drawn (G-Model › Settings › Point clouds). Only the display is thinned; the data keep every point.
    static var maxDisplayPoints: Int { PointBudget.display }

    override init() {
        super.init()
        view.controller = self
        view.scene = scene
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1)
        scene.background.contents = NSColor(calibratedWhite: 0.11, alpha: 1)
        view.antialiasingMode = .multisampling4X
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = false
        zUp.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        scene.rootNode.addChildNode(zUp)
        zUp.addChildNode(modelNode)
        zUp.addChildNode(axesNode)
        zUp.addChildNode(cropNode)
        zUp.addChildNode(overlayNode)
        modelNode.addChildNode(camerasNode)
        lookNode.camera = SCNCamera()
        modelNode.addChildNode(lookNode)
        let cam = SCNCamera()
        cam.fieldOfView = 45
        cam.zNear = 0.01
        cam.zFar = 1000
        cameraNode.camera = cam
        cameraNode.name = "gmodel.camera"
        scene.rootNode.addChildNode(cameraNode)
        view.pointOfView = cameraNode

        click.target = self
        click.action = #selector(handleClick(_:))
        view.addGestureRecognizer(click)
        pan.target = self
        pan.action = #selector(handlePan(_:))
        pan.isEnabled = false
        view.addGestureRecognizer(pan)
    }

    // MARK: Model geometry

    func setModel(_ m: ModelData?, flipV: Bool, shaded: Bool) {
        model = m
        modelNode.geometry = nil
        positionSource = nil
        otherSources = []
        materials = []
        guard let m else { return }
        let pdata = m.positions.withUnsafeBytes { Data($0) }
        positionSource = SCNGeometrySource(data: pdata, semantic: .vertex, vectorCount: m.vertexCount, usesFloatComponents: true,
                                           componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0,
                                           dataStride: MemoryLayout<SIMD3<Float>>.stride)
        if m.kind == .mesh {
            let n = m.vertexNormals()
            otherSources.append(SCNGeometrySource(data: n.withUnsafeBytes { Data($0) }, semantic: .normal, vectorCount: n.count,
                                                  usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                                  dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride))
            if !m.uvs.isEmpty {
                let t = m.uvs.map { flipV ? SIMD2<Float>($0.x, 1 - $0.y) : $0 }
                otherSources.append(SCNGeometrySource(data: t.withUnsafeBytes { Data($0) }, semantic: .texcoord, vectorCount: t.count,
                                                      usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4,
                                                      dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride))
            }
            for mat in m.materials {
                let s = SCNMaterial()
                s.isDoubleSided = true
                if let t = mat.texture, !m.uvs.isEmpty, let img = NSImage(contentsOf: t) {
                    s.diffuse.contents = img
                    s.lightingModel = shaded ? .lambert : .constant
                } else {
                    s.diffuse.contents = NSColor(calibratedWhite: 0.78, alpha: 1)
                    s.lightingModel = .lambert
                }
                materials.append(s)
            }
            if materials.isEmpty { let s = SCNMaterial(); s.isDoubleSided = true; s.lightingModel = .lambert; materials = [s] }
        } else {
            let c: [SIMD3<Float>] = m.colors.isEmpty
                ? [SIMD3<Float>](repeating: SIMD3(0.85, 0.85, 0.85), count: m.vertexCount)
                : m.colors.map { SIMD3(Float($0.x) / 255, Float($0.y) / 255, Float($0.z) / 255) }
            otherSources.append(SCNGeometrySource(data: c.withUnsafeBytes { Data($0) }, semantic: .color, vectorCount: c.count,
                                                  usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                                  dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride))
            let s = SCNMaterial()
            s.lightingModel = .constant
            s.diffuse.contents = NSColor.white
            materials = [s]
        }
        let (lo, hi) = m.bounds()
        radius = max(1e-3, Double(simd_length(hi - lo)) / 2)
    }

    /// Rebuilds only the index buffers (fast) from the edit masks.
    func updateVisibility(vertexAlive: [Bool], faceAlive: [Bool]) {
        guard let m = model, let ps = positionSource else { return }
        var elements: [SCNGeometryElement] = []
        var mats: [SCNMaterial] = []
        if m.kind == .mesh {
            let mc = max(1, m.materials.count)
            var idx = [[UInt32]](repeating: [], count: mc)
            for (fi, f) in m.faces.enumerated() where faceAlive[fi] {
                let k = m.faceMaterial.isEmpty ? 0 : min(mc - 1, Int(m.faceMaterial[fi]))
                idx[k].append(f.x); idx[k].append(f.y); idx[k].append(f.z)
            }
            for k in 0..<mc where !idx[k].isEmpty {
                elements.append(SCNGeometryElement(indices: idx[k], primitiveType: .triangles))
                mats.append(materials[min(k, materials.count - 1)])
            }
        } else {
            var alive = 0
            for a in vertexAlive where a { alive += 1 }
            let step = max(1, Int((Double(alive) / Double(Self.maxDisplayPoints)).rounded(.up)))
            var idx: [UInt32] = []
            idx.reserveCapacity(alive / step + 1)
            var k = 0
            for (i, a) in vertexAlive.enumerated() where a {
                if k % step == 0 { idx.append(UInt32(i)) }
                k += 1
            }
            if !idx.isEmpty {
                let el = SCNGeometryElement(indices: idx, primitiveType: .point)
                elements.append(el)
                mats.append(materials[0])
            }
        }
        let g = SCNGeometry(sources: [ps] + otherSources, elements: elements)
        g.materials = mats
        modelNode.geometry = g
        applyPointSize()
    }

    private func applyPointSize() {
        modelNode.geometry?.elements.forEach { e in
            if e.primitiveType == .point {
                e.pointSize = pointSize
                e.minimumPointScreenSpaceRadius = pointSize * 0.5
                e.maximumPointScreenSpaceRadius = pointSize * 2
            }
        }
    }

    func setPlacement(_ p: Similarity) {
        let R = p.R
        var m = matrix_identity_float4x4
        for c in 0..<3 {
            m[c] = SIMD4<Float>(Float(p.s * R[c][0]), Float(p.s * R[c][1]), Float(p.s * R[c][2]), 0)
        }
        m[3] = SIMD4<Float>(Float(p.t[0]), Float(p.t[1]), Float(p.t[2]), 1)
        modelNode.simdTransform = m
    }

    func setShading(shaded: Bool) {
        for s in materials where s.diffuse.contents is NSImage { s.lightingModel = shaded ? .lambert : .constant }
    }

    // MARK: Axes, grid, crop box, overlays

    static let red = NSColor(calibratedRed: 0.85, green: 0.25, blue: 0.22, alpha: 1)
    static let green = NSColor(calibratedRed: 0.30, green: 0.75, blue: 0.35, alpha: 1)
    static let blue = NSColor(calibratedRed: 0.25, green: 0.50, blue: 0.95, alpha: 1)
    static let saffron = NSColor(calibratedRed: 0xB8 / 255.0, green: 0x87 / 255.0, blue: 0x1F / 255.0, alpha: 1)

    private func material(_ c: NSColor, onTop: Bool = false) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = c
        m.isDoubleSided = true
        if onTop { m.readsFromDepthBuffer = false; m.writesToDepthBuffer = false }
        return m
    }

    /// Thin cylinder between two world points (in the zUp frame).
    private func bar(_ a: SIMD3<Double>, _ b: SIMD3<Double>, radius r: Double, color: NSColor, onTop: Bool = false) -> SCNNode {
        let d = b - a
        let len = simd_length(d)
        let cyl = SCNCylinder(radius: CGFloat(r), height: CGFloat(max(len, 1e-9)))
        cyl.radialSegmentCount = 8
        cyl.materials = [material(color, onTop: onTop)]
        let node = SCNNode(geometry: cyl)
        let mid = (a + b) / 2
        node.simdPosition = SIMD3<Float>(Float(mid.x), Float(mid.y), Float(mid.z))
        // Cylinder axis is +Y; rotate +Y onto d.
        if len > 1e-12 {
            let y = SIMD3<Float>(0, 1, 0), dir = SIMD3<Float>(Float(d.x / len), Float(d.y / len), Float(d.z / len))
            node.simdOrientation = simd_quatf(from: y, to: dir)
        }
        if onTop { node.renderingOrder = 100 }
        return node
    }

    private func ball(_ p: SIMD3<Double>, radius r: Double, color: NSColor, onTop: Bool = true) -> SCNNode {
        let s = SCNSphere(radius: CGFloat(r))
        s.segmentCount = 12
        s.materials = [material(color, onTop: onTop)]
        let n = SCNNode(geometry: s)
        n.simdPosition = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
        if onTop { n.renderingOrder = 101 }
        return n
    }

    /// Camera-facing label with a dark plate, drawn on top of the model. `size` is the text height in world units.
    private func label(_ text: String, at p: SIMD3<Double>, size: Double, color: NSColor = .white) -> SCNNode {
        let t = SCNText(string: text, extrusionDepth: 0)
        t.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        t.flatness = 0.2
        t.materials = [material(color, onTop: true)]
        let tn = SCNNode(geometry: t)
        let (lo, hi) = tn.boundingBox
        tn.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, 0)
        tn.renderingOrder = 102
        let plate = SCNPlane(width: CGFloat(hi.x - lo.x) + 6, height: CGFloat(hi.y - lo.y) + 4)
        plate.cornerRadius = 2
        plate.materials = [material(NSColor(calibratedWhite: 0, alpha: 0.6), onTop: true)]
        let pn = SCNNode(geometry: plate)
        pn.position = SCNVector3(0, 0, -0.05)
        pn.renderingOrder = 101
        let inner = SCNNode()
        inner.addChildNode(pn)
        inner.addChildNode(tn)
        inner.position = SCNVector3(0, CGFloat(hi.y - lo.y) * 0.5 + 6, 0)   // just above the anchor
        let holder = SCNNode()
        holder.addChildNode(inner)
        holder.simdPosition = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
        let k = CGFloat(size / 10)
        holder.scale = SCNVector3(k, k, k)
        let bb = SCNBillboardConstraint()
        bb.freeAxes = .all
        holder.constraints = [bb]
        return holder
    }

    /// Axes at the world origin and a grid on the ground plane (Z = 0).
    func setAxes(show: Bool, grid: Bool, extent: Double) {
        axesNode.childNodes.forEach { $0.removeFromParentNode() }
        guard show || grid else { return }
        let L = max(extent, 1e-3)
        let r = L * 0.0025
        if show {
            axesNode.addChildNode(bar(.zero, SIMD3(L, 0, 0), radius: r, color: Self.red))
            axesNode.addChildNode(bar(.zero, SIMD3(0, L, 0), radius: r, color: Self.green))
            axesNode.addChildNode(bar(.zero, SIMD3(0, 0, L), radius: r, color: Self.blue))
            axesNode.addChildNode(label("X", at: SIMD3(L * 1.05, 0, 0), size: L * 0.05, color: Self.red))
            axesNode.addChildNode(label("Y", at: SIMD3(0, L * 1.05, 0), size: L * 0.05, color: Self.green))
            axesNode.addChildNode(label("Z", at: SIMD3(0, 0, L * 1.05), size: L * 0.05, color: Self.blue))
        }
        if grid {
            // Spacing: a round number giving about 10–20 cells across the extent.
            let raw = L * 2 / 12
            let p10 = pow(10, floor(log10(raw)))
            let step = [1.0, 2.0, 5.0, 10.0].map { $0 * p10 }.first { $0 >= raw } ?? p10 * 10
            let half = ceil(L / step) * step
            // The grid lives in the zUp frame, so world coordinates are used directly.
            var local: [SCNVector3] = []
            var x = -half
            while x <= half + step * 0.01 {
                local += [SCNVector3(CGFloat(x), CGFloat(-half), 0), SCNVector3(CGFloat(x), CGFloat(half), 0)]
                local += [SCNVector3(CGFloat(-half), CGFloat(x), 0), SCNVector3(CGFloat(half), CGFloat(x), 0)]
                x += step
            }
            let src = SCNGeometrySource(vertices: local)
            let el = SCNGeometryElement(indices: (0..<UInt32(local.count)).map { $0 }, primitiveType: .line)
            let g = SCNGeometry(sources: [src], elements: [el])
            g.materials = [material(gridColor)]
            axesNode.addChildNode(SCNNode(geometry: g))
            axesNode.addChildNode(label(step >= 1 ? String(format: "grid %.0f", step) : String(format: "grid %.2g", step),
                                        at: SIMD3(half, -half, 0), size: L * 0.03, color: gridLabelColor))
        }
    }

    func setCropBox(_ box: (lo: SIMD3<Double>, hi: SIMD3<Double>)?) {
        cropNode.childNodes.forEach { $0.removeFromParentNode() }
        guard let b = box else { return }
        let lo = b.lo, hi = b.hi
        let c = [SIMD3(lo.x, lo.y, lo.z), SIMD3(hi.x, lo.y, lo.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(lo.x, hi.y, lo.z),
                 SIMD3(lo.x, lo.y, hi.z), SIMD3(hi.x, lo.y, hi.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(lo.x, hi.y, hi.z)]
        let edges = [(0, 1), (1, 2), (2, 3), (3, 0), (4, 5), (5, 6), (6, 7), (7, 4), (0, 4), (1, 5), (2, 6), (3, 7)]
        let r = max(simd_length(hi - lo), 1e-6) * 0.0015
        for (a, b) in edges { cropNode.addChildNode(bar(c[a], c[b], radius: r, color: Self.saffron, onTop: true)) }
    }

    struct Overlay {
        var points: [SIMD3<Double>]
        var closed: Bool
        var text: String
        var highlighted: Bool
    }

    func setOverlays(_ items: [Overlay], pending: [SIMD3<Double>], marks: [(SIMD3<Double>, String)], extent: Double) {
        overlayNode.childNodes.forEach { $0.removeFromParentNode() }
        let r = max(extent, 1e-3) * 0.004
        let text = max(extent, 1e-3) * 0.022
        for it in items {
            let col = it.highlighted ? Self.saffron : NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 1)
            for p in it.points { overlayNode.addChildNode(ball(p, radius: r, color: col)) }
            if it.points.count > 1 {
                for i in 1..<it.points.count { overlayNode.addChildNode(bar(it.points[i - 1], it.points[i], radius: r * 0.35, color: col, onTop: true)) }
                if it.closed, it.points.count > 2 {
                    overlayNode.addChildNode(bar(it.points[it.points.count - 1], it.points[0], radius: r * 0.35, color: col, onTop: true))
                }
            }
            if let first = it.points.first, !it.text.isEmpty {
                let anchor = it.points.count >= 2 ? it.points.reduce(.zero, +) / Double(it.points.count) : first
                overlayNode.addChildNode(label(it.text, at: anchor, size: text))
            }
        }
        for (i, p) in pending.enumerated() {
            overlayNode.addChildNode(ball(p, radius: r * 1.2, color: Self.saffron))
            if i > 0 { overlayNode.addChildNode(bar(pending[i - 1], p, radius: r * 0.4, color: Self.saffron, onTop: true)) }
        }
        for (p, name) in marks {
            overlayNode.addChildNode(ball(p, radius: r * 1.1, color: Self.blue))
            overlayNode.addChildNode(label(name, at: p, size: text * 0.9, color: NSColor(calibratedRed: 0.6, green: 0.8, blue: 1, alpha: 1)))
        }
    }

    // MARK: Camera

    /// Places a camera node to look at a sphere (world centre and radius) from a preset direction.
    static func place(_ node: SCNNode, _ preset: ViewPreset, center: SIMD3<Double>, radius r0: Double, orthographic: Bool) {
        guard let cam = node.camera else { return }
        let r = max(r0, 1e-3)
        let (eye, up) = preset.direction
        let fov = 45.0 * .pi / 180
        let dist = r / sin(fov / 2) * 1.05
        cam.fieldOfView = 45
        cam.zNear = max(dist - r * 3, r * 0.002)
        cam.zFar = dist + r * 6
        cam.usesOrthographicProjection = orthographic
        cam.orthographicScale = r * 1.1
        node.position = Axes.scene(center + eye * dist)
        node.look(at: Axes.scene(center), up: Axes.scene(up), localFront: SCNVector3(0, 0, -1))
    }

    /// Points the view's camera at a sphere (world centre and radius) from a preset direction.
    func setView(_ preset: ViewPreset, center: SIMD3<Double>, radius: Double, orthographic: Bool) {
        Self.place(cameraNode, preset, center: center, radius: radius, orthographic: orthographic)
        view.defaultCameraController.target = Axes.scene(center)
        view.defaultCameraController.worldUp = SCNVector3(0, 1, 0)
        view.pointOfView = cameraNode
    }

    /// Off-screen renders (for reports) from preset views, on a light background; the on-screen camera is untouched.
    func render(_ presets: [ViewPreset], center: SIMD3<Double>, radius: Double, size: CGSize = CGSize(width: 1600, height: 1000)) -> [ViewPreset: CGImage] {
        guard let device = MTLCreateSystemDefaultDevice() else { return [:] }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.autoenablesDefaultLighting = true
        let previous = scene.background.contents
        scene.background.contents = NSColor(calibratedWhite: 0.93, alpha: 1)
        defer { scene.background.contents = previous }
        let cam = SCNNode()
        cam.camera = SCNCamera()
        scene.rootNode.addChildNode(cam)
        defer { cam.removeFromParentNode() }
        renderer.pointOfView = cam
        var out: [ViewPreset: CGImage] = [:]
        for p in presets {
            Self.place(cam, p, center: center, radius: radius, orthographic: p != .iso)
            let img = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
            if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) { out[p] = cg }
        }
        return out
    }

    func setOrthographic(_ on: Bool, center: SIMD3<Double>) {
        guard let pov = view.pointOfView, let cam = pov.camera else { return }
        let d = simd_length(SIMD3<Double>(Double(pov.position.x), Double(pov.position.y), Double(pov.position.z))
                            - SIMD3<Double>(Double(Axes.scene(center).x), Double(Axes.scene(center).y), Double(Axes.scene(center).z)))
        cam.orthographicScale = d * tan(cam.fieldOfView * .pi / 360)
        cam.usesOrthographicProjection = on
    }

    // MARK: Picking

    func projector() -> Projector {
        let size = view.bounds.size
        var proj = Projector(matrix: matrix_identity_double4x4, size: size, flipY: false, fallback: nil)
        guard let pov = view.pointOfView, let cam = pov.camera, size.width > 0, size.height > 0 else { return proj }
        let P = simd_double4x4(scn: cam.projectionTransform(withViewportSize: size))
        let V = simd_double4x4(float: pov.simdWorldTransform.inverse)
        let Z = simd_double4x4(float: zUp.simdWorldTransform)
        proj.matrix = P * V * Z
        // Self-check against SceneKit's own projection; flip or fall back if the convention differs.
        let samples: [SIMD3<Double>] = [.zero, SIMD3(radius * 0.3, -radius * 0.2, radius * 0.1), SIMD3(-radius * 0.25, radius * 0.3, -radius * 0.15)]
        func sk(_ w: SIMD3<Double>) -> SIMD3<Double> {
            let q = view.projectPoint(Axes.scene(w))
            return SIMD3(Double(q.x), Double(q.y), Double(q.z))
        }
        func err(_ flip: Bool) -> Double {
            var p2 = proj
            p2.flipY = flip
            var e = 0.0
            for s in samples {
                guard let a = p2.project(s) else { return .infinity }
                let b = sk(s)
                e = max(e, abs(a.x - b.x) + abs(a.y - b.y))
            }
            return e
        }
        if err(false) <= 2 { return proj }
        if err(true) <= 2 { proj.flipY = true; return proj }
        proj.fallback = { w in sk(w) }
        return proj
    }

    @objc private func handleClick(_ g: NSClickGestureRecognizer) {
        let loc = g.location(in: view)
        if onCameraPick != nil, !camerasNode.childNodes.isEmpty {
            let hits = view.hitTest(loc, options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
            for h in hits {
                var n: SCNNode? = h.node
                while let c = n, c !== camerasNode {
                    if let name = c.name, name.hasPrefix("cam:") { onCameraPick?(String(name.dropFirst(4))); return }
                    n = c.parent
                }
            }
        }
        onPick?(pick(at: loc))
    }

    // MARK: Background

    /// Background of the 3D view; the grid switches to dark lines on light backgrounds.
    func setBackground(_ c: NSColor) {
        view.backgroundColor = c
        scene.background.contents = c
        let rgb = c.usingColorSpace(.deviceRGB) ?? c
        let lum = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        gridColor = lum > 0.55 ? NSColor(calibratedWhite: 0, alpha: 0.22) : NSColor(calibratedWhite: 1, alpha: 0.18)
        gridLabelColor = lum > 0.55 ? NSColor(calibratedWhite: 0.25, alpha: 1) : NSColor(calibratedWhite: 0.8, alpha: 1)
    }

    // MARK: Cameras (photos floating around the model)

    struct DisplayCamera {
        var name: String
        var pose: CameraPose
        var color: NSColor
        var thumbnail: NSImage?
    }

    /// SceneKit transform of a camera in the model's file frame (SceneKit cameras look along −Z with +Y up,
    /// COLMAP/OpenCV cameras along +Z with +Y down). `origin` is the model's re-centring offset.
    static func cameraTransform(_ pose: CameraPose, origin: SIMD3<Double>) -> simd_float4x4 {
        let Rcw = pose.R.transpose                                  // camera axes in world
        let M = Rcw * simd_double3x3(diagonal: SIMD3(1, -1, -1))
        let c = pose.center - origin
        return simd_float4x4(columns: (SIMD4<Float>(Float(M[0].x), Float(M[0].y), Float(M[0].z), 0),
                                       SIMD4<Float>(Float(M[1].x), Float(M[1].y), Float(M[1].z), 0),
                                       SIMD4<Float>(Float(M[2].x), Float(M[2].y), Float(M[2].z), 0),
                                       SIMD4<Float>(Float(c.x), Float(c.y), Float(c.z), 1)))
    }

    /// Draws each camera as a frustum with its photo on the image plane; clicking one reports its name.
    func setCameras(_ cams: [DisplayCamera], origin: SIMD3<Double>, depth d: Double, showPhotos: Bool) {
        camerasNode.childNodes.forEach { $0.removeFromParentNode() }
        for cam in cams {
            let node = SCNNode()
            node.name = "cam:\(cam.name)"
            node.simdTransform = Self.cameraTransform(cam.pose, origin: origin)
            let I = cam.pose.intrinsics
            let hw = CGFloat(Double(I.width) / (2 * I.fx) * d), hh = CGFloat(Double(I.height) / (2 * I.fy) * d), z = CGFloat(-d)
            let corners = [SCNVector3(-hw, -hh, z), SCNVector3(hw, -hh, z), SCNVector3(hw, hh, z), SCNVector3(-hw, hh, z)]
            let verts = [SCNVector3(CGFloat(0), CGFloat(0), CGFloat(0))] + corners
            let idx: [UInt32] = [0, 1, 0, 2, 0, 3, 0, 4, 1, 2, 2, 3, 3, 4, 4, 1]
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [SCNGeometryElement(indices: idx, primitiveType: .line)])
            g.materials = [material(cam.color)]
            node.addChildNode(SCNNode(geometry: g))
            let plane = SCNPlane(width: 2 * hw, height: 2 * hh)
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.isDoubleSided = true
            if showPhotos, let t = cam.thumbnail { m.diffuse.contents = t } else { m.diffuse.contents = cam.color.withAlphaComponent(0.25) }
            plane.materials = [m]
            let pn = SCNNode(geometry: plane)
            pn.position = SCNVector3(CGFloat(0), CGFloat(0), z)
            node.addChildNode(pn)
            camerasNode.addChildNode(node)
        }
    }

    /// Looks through a photo's camera (its position, direction and field of view).
    func lookThrough(_ pose: CameraPose, origin: SIMD3<Double>, extent: Double) {
        guard let cam = lookNode.camera else { return }
        lookNode.simdTransform = Self.cameraTransform(pose, origin: origin)
        cam.projectionDirection = .vertical
        cam.fieldOfView = CGFloat(pose.intrinsics.verticalFOVDegrees)
        cam.usesOrthographicProjection = false
        cam.zNear = max(extent * 1e-4, 1e-4)
        cam.zFar = extent * 50
        view.allowsCameraControl = false
        view.pointOfView = lookNode
        lookingThrough = true
    }

    func exitLookThrough() {
        lookingThrough = false
        view.allowsCameraControl = !lassoEnabled
        view.pointOfView = cameraNode
    }

    /// Mesh: SceneKit hit test. Cloud: the nearest displayed point within 8 points of the click.
    func pick(at loc: CGPoint) -> SIMD3<Double>? {
        guard let m = model else { return nil }
        if m.kind == .mesh {
            let hits = view.hitTest(loc, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .ignoreHiddenNodes: true])
            if let h = hits.first(where: { $0.node === modelNode }) { return Axes.world(h.worldCoordinates) }
            return nil
        }
        guard let el = modelNode.geometry?.elements.first else { return nil }
        let proj = projector()
        let M = modelNode.simdWorldTransform    // includes zUp; we need world (zUp frame) coordinates
        let Zinv = zUp.simdWorldTransform.inverse
        let toWorld = Zinv * M
        var best: (d: Double, z: Double, p: SIMD3<Double>)?
        let tol = 8.0
        el.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for k in 0..<(raw.count / 4) {
                let i = raw.load(fromByteOffset: k * 4, as: UInt32.self)
                let lp = m.positions[Int(i)]
                let w4 = toWorld * SIMD4<Float>(lp.x, lp.y, lp.z, 1)
                let w = SIMD3<Double>(Double(w4.x), Double(w4.y), Double(w4.z))
                guard let s = proj.project(w) else { continue }
                let dx = s.x - Double(loc.x), dy = s.y - Double(loc.y)
                if abs(dx) > tol || abs(dy) > tol { continue }
                let d = (dx * dx + dy * dy).squareRoot()
                guard d <= tol else { continue }
                // Prefer the front-most point among those near the cursor.
                if best == nil || s.z < best!.z - 1e-6 || (abs(s.z - best!.z) <= 1e-6 && d < best!.d) { best = (d, s.z, w) }
            }
        }
        return best?.p
    }

    private var lassoPoints: [CGPoint] = []
    @objc private func handlePan(_ g: NSPanGestureRecognizer) {
        let p = g.location(in: view)
        switch g.state {
        case .began: lassoPoints = [p]
        case .changed:
            if let l = lassoPoints.last, hypot(l.x - p.x, l.y - p.y) > 3 { lassoPoints.append(p) }
        case .ended:
            lassoPoints.append(p)
            let pts = lassoPoints
            lassoPoints = []
            view.lassoLayer.points = []
            if pts.count >= 3 { onLasso?(pts) }
            return
        default:
            lassoPoints = []
        }
        view.lassoLayer.points = lassoPoints
    }

    /// Ray-casting point-in-polygon.
    static func inside(_ x: Double, _ y: Double, _ poly: [CGPoint]) -> Bool {
        var c = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let xi = Double(poly[i].x), yi = Double(poly[i].y), xj = Double(poly[j].x), yj = Double(poly[j].y)
            if (yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi { c.toggle() }
            j = i
        }
        return c
    }

    func snapshot() -> NSImage { view.snapshot() }
}

/// SwiftUI wrapper; the controller owns the view so it survives tab switches.
struct ModelSceneHost: NSViewRepresentable {
    let controller: ModelSceneController
    func makeNSView(context: Context) -> ModelSCNView { controller.view }
    func updateNSView(_ v: ModelSCNView, context: Context) {}
}
