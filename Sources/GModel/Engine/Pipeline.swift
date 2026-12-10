import Foundation

enum Engine: String, CaseIterable, Identifiable, Codable {
    case colmapOpenMVS = "COLMAP + OpenMVS"
    case objectCapture = "Apple Object Capture"
    var id: String { rawValue }
    var folderName: String { self == .colmapOpenMVS ? "colmap_openmvs" : "object_capture" }
}

enum Quality: String, CaseIterable, Identifiable, Codable {
    case preview = "Preview", standard = "Standard", high = "High"
    var id: String { rawValue }
    /// OpenMVS --resolution-level (0 = full resolution, each level halves it).
    var resolutionLevel: Int { self == .preview ? 2 : (self == .standard ? 1 : 0) }
    /// COLMAP image_undistorter --max_image_size.
    var maxImageSize: Int { self == .preview ? 1600 : (self == .standard ? 2400 : 3600) }
}

enum MatcherChoice: String, CaseIterable, Identifiable, Codable {
    case auto = "Automatic", exhaustive = "Exhaustive", sequential = "Sequential"
    var id: String { rawValue }
}

struct RunOptions {
    var quality: Quality = .standard
    var matcher: MatcherChoice = .auto
    var makeDense = true
    var makeMesh = true
    var refineMesh = false
    var useMasks = true
    var maskDense = true
}

enum StepStatus: String, Codable { case pending, running, done, failed, skipped }

struct StepRecord: Identifiable, Codable {
    var id = UUID()
    var engine: String
    var name: String
    var status: StepStatus = .pending
    var seconds: Double = 0
    var note: String = ""
}

/// What one engine produced, with the measurements that go into the report.
struct EngineResult: Codable {
    var engine: String
    var folder: String
    var sparsePLY: String?
    var densePLY: String?
    var meshOBJ: String?
    var meshUSDZ: String?
    var imagesTotal: Int
    var imagesRegistered: Int?
    var sparsePoints: Int?
    var densePoints: Int?
    var meshVertices: Int?
    var meshFaces: Int?
    var meanReprojectionErrorPx: Double?
    var meanTrackLength: Double?
    var seconds: Double = 0
    var settings: [String: String] = [:]
    var notes: [String] = []
}

/// Callbacks a pipeline uses to report what it is doing.
struct PipelineContext: @unchecked Sendable {
    let cancel: CancelFlag
    let log: @Sendable (String) -> Void
    let step: @Sendable (String, StepStatus, Double, String) -> Void   // name, status, seconds, note
    let progress: @Sendable (Double) -> Void
}
