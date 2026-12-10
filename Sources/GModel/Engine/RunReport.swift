import Foundation

/// Processing report written next to the outputs: report.json (complete) and report.txt (readable).
struct RunReport: Codable {
    var app = "\(AppInfo.name) — \(AppInfo.credit)"
    var created: String
    var inputFolder: String
    var images: Int
    var masks: Int
    var fromGFrames: Bool
    var sourceVideo: String?
    var quality: String
    var matcher: String
    var engines: [EngineResult]
    var steps: [StepRecord]
    var tools: [String: String]
    var errors: [String]

    func write(to folder: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: folder.appendingPathComponent("report.json"))
        try text().write(to: folder.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
    }

    static func fmt(_ v: Int?) -> String { v.map { $0.formatted() } ?? "—" }

    func text() -> String {
        var r: [String] = []
        r.append("\(AppInfo.name) report — \(created)")
        r.append("Developed by Aymen Aiblu")
        r.append("")
        r.append("Input:   \(inputFolder)")
        r.append("Images:  \(images)\(masks > 0 ? ", \(masks) masks" : "")\(fromGFrames ? " (G-Frames set)" : "")")
        if let v = sourceVideo { r.append("Source video: \(v)") }
        r.append("Quality: \(quality); matcher: \(matcher)")
        r.append("")
        // Comparison table
        let rows: [(String, (EngineResult) -> String)] = [
            ("Registered images", { e in e.imagesRegistered.map { "\($0) / \(e.imagesTotal)" } ?? "—" }),
            ("Sparse points", { RunReport.fmt($0.sparsePoints) }),
            ("Mean reprojection error (px)", { $0.meanReprojectionErrorPx.map { String(format: "%.3f", $0) } ?? "—" }),
            ("Mean track length", { $0.meanTrackLength.map { String(format: "%.2f", $0) } ?? "—" }),
            ("Dense points", { RunReport.fmt($0.densePoints) }),
            ("Mesh vertices", { RunReport.fmt($0.meshVertices) }),
            ("Mesh faces", { RunReport.fmt($0.meshFaces) }),
            ("Processing time", { e in Self.duration(e.seconds) })
        ]
        let head = ["Measure"] + engines.map { $0.engine }
        var table = [head]
        for (name, f) in rows { table.append([name] + engines.map(f)) }
        let widths = (0..<head.count).map { c in table.map { $0[c].count }.max() ?? 0 }
        for (i, row) in table.enumerated() {
            r.append(row.enumerated().map { $1.padding(toLength: widths[$0] + 2, withPad: " ", startingAt: 0) }.joined())
            if i == 0 { r.append(widths.map { String(repeating: "-", count: $0) + "  " }.joined()) }
        }
        r.append("")
        for e in engines {
            r.append("[\(e.engine)]  \(e.folder)")
            for (k, v) in e.settings.sorted(by: { $0.key < $1.key }) { r.append("  \(k): \(v)") }
            if let p = e.densePLY { r.append("  point cloud: \(p)") }
            if let p = e.sparsePLY { r.append("  sparse cloud: \(p)") }
            if let p = e.meshOBJ { r.append("  mesh (OBJ): \(p)") }
            if let p = e.meshUSDZ { r.append("  mesh (USDZ): \(p)") }
            for n in e.notes { r.append("  note: \(n)") }
            r.append("")
        }
        r.append("Steps")
        for s in steps {
            r.append("  \(s.engine) · \(s.name): \(s.status.rawValue)\(s.seconds > 0 ? " in " + Self.duration(s.seconds) : "")\(s.note.isEmpty ? "" : " (\(s.note))")")
        }
        if !errors.isEmpty {
            r.append("")
            r.append("Errors")
            for e in errors { r.append("  \(e)") }
        }
        r.append("")
        r.append("Tools")
        for (k, v) in tools.sorted(by: { $0.key < $1.key }) { r.append("  \(k): \(v)") }
        r.append("")
        r.append("Scale: photogrammetry from images alone has no metric scale. Set a real length in the Model tab (Measure) or fit control points (Geo) before measuring.")
        return r.joined(separator: "\n") + "\n"
    }

    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        if t < 60 { return "\(t) s" }
        if t < 3600 { return "\(t / 60) min \(t % 60) s" }
        return "\(t / 3600) h \((t % 3600) / 60) min"
    }
}
