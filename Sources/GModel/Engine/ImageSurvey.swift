import Foundation
import ImageIO

/// Reads image sizes and camera EXIF (header only, fast) to decide how COLMAP should model the cameras.
///
/// COLMAP's `--ImageReader.single_camera 1` silently skips every image whose size differs from the first one.
/// Crowd-sourced photo sets (several phones and cameras, portrait and landscape) therefore lost most of their
/// images. G-Model now shares one camera only when every image has the same size and comes from the same camera.
struct ImageSurvey {
    struct Info: Hashable {
        var width: Int
        var height: Int
        var make: String
        var model: String
        var focal: Double       // mm, 0 when unknown
    }

    enum CameraPlan: Equatable {
        case shared            // one camera for all images
        case perImage          // one camera per image (mixed sizes or cameras)
    }

    var infos: [URL: Info] = [:]
    var unreadable: [URL] = []

    static func run(_ images: [URL]) -> ImageSurvey {
        var s = ImageSurvey()
        for u in images {
            if let i = info(u) { s.infos[u] = i } else { s.unreadable.append(u) }
        }
        return s
    }

    static func info(_ url: URL) -> Info? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        // Stored pixel size (EXIF orientation is ignored): that is what COLMAP reads.
        let w = (p[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (p[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let make = (tiff?[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (tiff?[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let focal = (exif?[kCGImagePropertyExifFocalLength] as? Double) ?? 0
        guard w > 0, h > 0 else { return nil }
        return Info(width: w, height: h, make: make, model: model, focal: focal)
    }

    /// Distinct size + camera groups.
    var groups: [Info: Int] {
        var g: [Info: Int] = [:]
        for i in infos.values { g[i, default: 0] += 1 }
        return g
    }

    var distinctSizes: Int { Set(infos.values.map { "\($0.width)x\($0.height)" }).count }

    /// One shared camera only when every image has the same size and camera (make, model, focal length).
    /// G-Frames sets come from one video, so they always qualify when their sizes agree.
    func plan(fromGFrames: Bool) -> CameraPlan {
        guard !infos.isEmpty else { return .perImage }
        if fromGFrames { return distinctSizes == 1 ? .shared : .perImage }
        return groups.count == 1 ? .shared : .perImage
    }

    func summary() -> String {
        let g = groups.sorted { $0.value > $1.value }
        let parts = g.prefix(4).map { (i, n) -> String in
            let cam = [i.make, i.model].filter { !$0.isEmpty }.joined(separator: " ")
            return "\(n) × \(i.width)×\(i.height)\(cam.isEmpty ? "" : " " + cam)\(i.focal > 0 ? String(format: " %.1f mm", i.focal) : "")"
        }
        var s = parts.joined(separator: "; ")
        if g.count > 4 { s += "; and \(g.count - 4) more groups" }
        return s
    }
}
