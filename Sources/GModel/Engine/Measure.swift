import Foundation
import simd

/// A measurement on the model, stored in world coordinates (after levelling, rotation and scale).
/// Maths checked in validation/measure (distance components, tilted-polygon area, plan area, perimeter).
struct Measurement: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case point = "Point", distance = "Distance", polyline = "Path", area = "Area" }
    var id = UUID()
    var kind: Kind
    var name: String
    var points: [[Double]]
    var p: [SIMD3<Double>] { points.map { SIMD3($0[0], $0[1], $0[2]) } }

    struct Distance {
        var length: Double, dx: Double, dy: Double, dz: Double, horizontal: Double, slopeDegrees: Double, bearingDegrees: Double
    }

    /// Bearing is measured clockwise from model +Y (north once georeferenced with heading 0) → pass the heading.
    static func distance(_ a: SIMD3<Double>, _ b: SIMD3<Double>, northOffsetDegrees: Double = 0) -> Distance {
        let d = b - a
        let h = (d.x * d.x + d.y * d.y).squareRoot()
        let slope = atan2(d.z, h) * 180 / .pi
        var bearing = atan2(d.x, d.y) * 180 / .pi + northOffsetDegrees
        bearing = (bearing.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return Distance(length: simd_length(d), dx: d.x, dy: d.y, dz: d.z, horizontal: h, slopeDegrees: slope, bearingDegrees: bearing)
    }

    /// True area of a (planar or nearly planar) 3D polygon by Newell's method, its plan (XY) area, and perimeter.
    static func polygon(_ p: [SIMD3<Double>]) -> (area: Double, planArea: Double, perimeter: Double) {
        guard p.count >= 3 else {
            return (0, 0, p.count == 2 ? simd_length(p[1] - p[0]) * 2 : 0)
        }
        var n = SIMD3<Double>.zero, plan = 0.0, per = 0.0
        for i in 0..<p.count {
            let a = p[i], b = p[(i + 1) % p.count]
            n += SIMD3((a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y))
            plan += a.x * b.y - b.x * a.y
            per += simd_length(b - a)
        }
        return (simd_length(n) / 2, abs(plan) / 2, per)
    }

    static func pathLength(_ p: [SIMD3<Double>]) -> Double {
        guard p.count > 1 else { return 0 }
        return (1..<p.count).reduce(0) { $0 + simd_length(p[$1] - p[$1 - 1]) }
    }

    /// Readable lines for the sidebar, CSV and report. `unit` is "m" once scaled, otherwise "units".
    func summary(unit: String, north: Double, geo: Georeference?, length: ((Double) -> String)? = nil, areaText: ((Double) -> String)? = nil) -> [(String, String)] {
        let pts = p
        func f(_ v: Double) -> String { length?(v) ?? String(format: "%.3f %@", v, unit) }
        func ar(_ v: Double) -> String { areaText?(v) ?? String(format: "%.3f %@²", v, unit) }
        switch kind {
        case .point:
            guard let a = pts.first else { return [] }
            var out = [("X, Y, Z", String(format: "%.3f, %.3f, %.3f", a.x, a.y, a.z))]
            if let g = geo {
                let gp = g.geodetic(a)
                out.append(("Lat, Lon", String(format: "%.7f°, %.7f°", gp.lat, gp.lon)))
                out.append(("Height", String(format: "%.2f m", gp.h)))
                let u = g.utm(a)
                out.append(("UTM \(g.utmZone)", String(format: "E %.3f  N %.3f", u.e, u.n)))
            }
            return out
        case .distance:
            guard pts.count >= 2 else { return [] }
            let d = Measurement.distance(pts[0], pts[1], northOffsetDegrees: north)
            return [("Length", f(d.length)), ("Horizontal", f(d.horizontal)),
                    ("ΔX, ΔY, ΔZ", String(format: "%.3f, %.3f, %.3f", d.dx, d.dy, d.dz)),
                    ("Height difference", f(abs(d.dz))),
                    ("Slope", String(format: "%.2f°", d.slopeDegrees)),
                    (geo == nil ? "Direction (from +Y)" : "Bearing (from north)", String(format: "%.1f°", d.bearingDegrees))]
        case .polyline:
            var h = 0.0
            for i in 1..<max(1, pts.count) { let d = pts[i] - pts[i - 1]; h += (d.x * d.x + d.y * d.y).squareRoot() }
            return [("Length", f(Measurement.pathLength(pts))), ("Plan length", f(h)), ("Vertices", "\(pts.count)")]
        case .area:
            let a = Measurement.polygon(pts)
            return [("Area", ar(a.area)), ("Plan area", ar(a.planArea)),
                    ("Perimeter", f(a.perimeter)), ("Vertices", "\(pts.count)")]
        }
    }
}
