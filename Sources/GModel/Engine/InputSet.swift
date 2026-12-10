import Foundation

/// The image set to reconstruct. Understands G-Frames output folders
/// (images/, masks/, frames.csv, analysis.json) but works with any folder of photos.
struct InputSet {
    let root: URL               // the folder the user chose
    let imagesFolder: URL
    let images: [URL]
    let masksFolder: URL?
    let maskCount: Int
    let fromGFrames: Bool
    let segments: Int           // tracking segments reported by G-Frames (1 if unknown)
    let pinhole: (f: Double, cx: Double, cy: Double)?   // exact intrinsics for G-Frames 360° views
    let sourceVideo: String?
    /// Views made from 360° photos (views360.json next to images/): the views of each shot form a COLMAP rig.
    var rig: Panorama360.Rig? = nil

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "tif", "tiff", "heic", "insp"]

    static func scan(_ folder: URL) throws -> InputSet {
        let fm = FileManager.default
        var imagesFolder = folder
        let sub = folder.appendingPathComponent("images", isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue { imagesFolder = sub }
        let names = (try? fm.contentsOfDirectory(atPath: imagesFolder.path)) ?? []
        let images = names
            .filter { imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) && !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { imagesFolder.appendingPathComponent($0) }
        guard !images.isEmpty else { throw GModelError.noImages }

        // Masks: G-Frames writes masks/<image name>.png next to images/ (COLMAP convention).
        var masksFolder: URL?
        var maskCount = 0
        let m = imagesFolder.deletingLastPathComponent().appendingPathComponent("masks", isDirectory: true)
        if fm.fileExists(atPath: m.path, isDirectory: &isDir), isDir.boolValue {
            maskCount = images.filter { fm.fileExists(atPath: m.appendingPathComponent($0.lastPathComponent + ".png").path) }.count
            if maskCount > 0 { masksFolder = m }
        }

        let base = imagesFolder.deletingLastPathComponent()
        let csv = base.appendingPathComponent("frames.csv")
        let json = base.appendingPathComponent("analysis.json")
        let fromGFrames = fm.fileExists(atPath: csv.path) && fm.fileExists(atPath: json.path)
        var segments = 1
        if let text = try? String(contentsOf: csv, encoding: .utf8) {
            let rows = text.split(separator: "\n").dropFirst()
            var segs = Set<Substring>()
            for r in rows {
                let f = r.split(separator: ",", omittingEmptySubsequences: false)
                if f.count > 7 { segs.insert(f[7]) }
            }
            segments = max(1, segs.count)
        }
        var pinhole: (f: Double, cx: Double, cy: Double)?
        var video: String?
        if let d = try? Data(contentsOf: json),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let v = obj["video"] as? [String: Any] { video = v["file"] as? String }
            if let p = obj["params"] as? [String: Any], (p["equirectangular"] as? Bool) == true,
               let size = p["viewSize"] as? Double, let fov = p["viewFOV"] as? Double {
                let f = (size / 2) / tan(fov * Double.pi / 360)
                pinhole = (f: f, cx: size / 2, cy: size / 2)
            }
        }
        var rig: Panorama360.Rig?
        if let d = try? Data(contentsOf: base.appendingPathComponent("views360.json")),
           let r = try? JSONDecoder().decode(Panorama360.Rig.self, from: d) {
            rig = r
            pinhole = (f: r.focal, cx: Double(r.size) / 2, cy: Double(r.size) / 2)
        }
        return InputSet(root: folder, imagesFolder: imagesFolder, images: images, masksFolder: masksFolder,
                        maskCount: maskCount, fromGFrames: fromGFrames, segments: segments,
                        pinhole: pinhole, sourceVideo: video, rig: rig)
    }

    func maskURL(for image: URL) -> URL? {
        guard let m = masksFolder else { return nil }
        let u = m.appendingPathComponent(image.lastPathComponent + ".png")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}
