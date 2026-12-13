import Foundation

/// How many points G-Model samples, loads, draws and uses for drawings. Every number is a setting
/// (G-Model › Settings › Point clouds, and the Object Capture cloud also in the Reconstruct tab). The defaults keep
/// large models responsive on a 16 GB Mac; raise them for larger models when the Mac has the memory.
enum PointBudget {
    static let sampledKey = "points.sampledCloud"   // 0 = by quality preset (1 / 3 / 6 million)
    static let loadKey = "points.load"              // 0 = every point in the file
    static let displayKey = "points.display"
    static let drawingKey = "points.drawings"

    static let defaultLoad = 12_000_000
    static let defaultDisplay = 5_000_000
    static let defaultDrawings = 8_000_000

    /// Choices offered in the pickers.
    static let sampledChoices = [1, 3, 6, 10, 15, 20, 30, 50, 75, 100].map { $0 * 1_000_000 }
    static let loadChoices = [12, 20, 30, 50, 75, 100].map { $0 * 1_000_000 }
    static let displayChoices = [2, 5, 10, 20, 30].map { $0 * 1_000_000 }
    static let drawingChoices = [4, 8, 16, 32].map { $0 * 1_000_000 }
    static let exportChoices = [1, 2, 5, 10, 20, 50].map { $0 * 1_000_000 }

    private static func value(_ key: String, _ fallback: Int) -> Int {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.integer(forKey: key)
    }

    /// Points sampled from an Object Capture mesh after a run; 0 = by quality preset.
    static var sampledSetting: Int { max(0, value(sampledKey, 0)) }

    static func sampledCloud(for quality: Quality) -> Int {
        let v = sampledSetting
        if v > 0 { return v }
        switch quality {
        case .preview: return 1_000_000
        case .standard: return 3_000_000
        case .high: return 6_000_000
        }
    }

    /// Largest number of points read when a point cloud file is opened; larger files are thinned evenly.
    static var loadLimit: Int {
        let v = value(loadKey, defaultLoad)
        return v > 0 ? v : Int.max
    }

    /// Points drawn in the 3D views. Only the display is thinned; measurements, edits and exports use every point.
    static var display: Int { max(100_000, value(displayKey, defaultDisplay)) }

    /// Points used by Plans & Sections: meshes are sampled to this many, larger clouds are thinned to it.
    static var drawings: Int { max(500_000, value(drawingKey, defaultDrawings)) }

    static func label(_ n: Int) -> String {
        n % 1_000_000 == 0 ? "\(n / 1_000_000) million" : n.formatted()
    }

    /// Rough memory a cloud of `n` points needs while G-Model works on it (positions, colours, copies).
    static func memoryNote(_ n: Int) -> String {
        let gb = Double(n) * 40 / 1_000_000_000
        return gb < 1 ? String(format: "about %.0f MB of memory", gb * 1000) : String(format: "about %.1f GB of memory", gb)
    }
}
